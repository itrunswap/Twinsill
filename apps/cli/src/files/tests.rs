use super::*;
use nexdesk_files::{STREAM_THRESHOLD, TransferStore};
use nexdesk_session::{
    envelope::{decode, decode_native_file, encode, encode_native_file},
    rpc::Pipe,
};
use std::{fs, future::ready};
use tokio::sync::mpsc;

#[test]
fn transfer_arguments_preserve_local_drives_and_split_only_the_remote_operand() -> Result<()> {
    let parse = |command: &str, args: &[&str]| {
        let argv = args.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        let options = crate::args::parse(command, &argv)?;
        Ok::<_, Box<dyn std::error::Error>>((options.target.to_owned(), options.transfer.unwrap()))
    };
    let (target, push) = parse(
        "push",
        &[
            r"C:\Users\me\file.txt",
            "Home PC:/My Files",
            "--server",
            "https://desk.test",
            "--engine",
            "auto",
        ],
    )?;
    assert!(push.push);
    assert_eq!(target, "Home PC");
    assert_eq!(push.local, Path::new(r"C:\Users\me\file.txt"));
    assert_eq!(push.remote.0, ["My Files"]);
    let (target, pull) = parse(
        "pull",
        &[
            r"012345678:C:\Users\me\a.txt",
            r"D:\receive",
            "--pin",
            "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        ],
    )?;
    assert_eq!(target, "012345678");
    assert!(!pull.push);
    assert_eq!(pull.remote.0, ["drive-C", "Users", "me", "a.txt"]);
    assert_eq!(pull.local, Path::new(r"D:\receive"));
    assert!(parse("push", &["file", "PC:/"])?.1.remote.0.is_empty());
    for bad in [
        "missing",
        ":a",
        "host:",
        "host:/",
        r"C:\not-a-target",
        "host:../secret",
        r"host:C:relative",
        "host:name:stream",
    ] {
        assert!(parse("pull", &[bad, "local"]).is_err(), "{bad}");
    }
    for flags in [
        vec!["a", "pc:/", "--engine", "wrong"],
        vec!["local"],
        vec!["a", "pc:/", "--control"],
        vec!["a", "pc:/", "--account"],
        vec!["a", "pc:/", "--server"],
    ] {
        assert!(parse("push", &flags).is_err());
    }
    Ok(())
}

// A real RPC channel and TransferStore, with only the network substituted.
struct LocalPipe {
    tx: mpsc::Sender<Vec<u8>>,
    rx: mpsc::Receiver<Vec<u8>>,
}

impl Pipe for LocalPipe {
    fn wait_open(&self) -> impl Future<Output = bool> + Send {
        ready(true)
    }
    fn is_closed(&self) -> bool {
        self.tx.is_closed()
    }
    fn send(&self, packet: &[u8]) -> bool {
        self.tx.try_send(packet.to_vec()).is_ok()
    }
    async fn recv(&mut self) -> Option<Vec<u8>> {
        self.rx.recv().await
    }
}

fn link(path: &Path, mode: TransferMode, corrupt: bool) -> Result<Rpc> {
    let root = Root::open(path)?;
    let mut store = TransferStore::default();
    store.configure(mode, None)?;
    let (tx, mut requests) = mpsc::channel::<Vec<u8>>(64);
    let (replies, rx) = mpsc::channel(64);
    let (rpc, _) = Rpc::bounded(LocalPipe { tx, rx }, window(mode), mode);
    tokio::spawn(async move {
        let decode = if mode == TransferMode::NativeV3 {
            decode_native_file::<FileRequest>
        } else {
            decode::<FileRequest>
        };
        let encode = if mode == TransferMode::NativeV3 {
            encode_native_file
        } else {
            encode
        };
        while let Some(packet) = requests.recv().await {
            let (id, request, data) = decode(&packet).unwrap();
            let (reply, mut bytes) = match store.execute(&root, request, &data, || false) {
                Ok((reply, bytes)) => (Ok(reply), bytes),
                Err(error) => (Err(error), vec![]),
            };
            if corrupt && !bytes.is_empty() {
                bytes[0] ^= 1;
            }
            if replies
                .send(encode(id, &reply, bytes).unwrap())
                .await
                .is_err()
            {
                break;
            }
        }
    });
    Ok(rpc)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn round_trip_both_block_sizes_empty_and_streaming_verify_before_publish() -> Result<()> {
    for (mode, size) in [
        (TransferMode::Legacy, 0),
        (TransferMode::Legacy, 310_007),
        (TransferMode::NativeV3, STREAM_THRESHOLD as usize + 1),
    ] {
        let dir = tempfile::tempdir()?;
        let remote = tempfile::tempdir()?;
        let sink = tempfile::tempdir()?;
        let path = dir.path().join("item.txt");
        let data: Vec<_> = (0..size).map(|i| (i % 251) as u8).collect();
        fs::write(&path, &data)?;
        let rpc = link(remote.path(), mode, false)?;
        Transfer::parse("push", path.to_str().unwrap(), "dev:/")?
            .1
            .copy(&rpc)
            .await?;
        assert_eq!(fs::read(remote.path().join("item.txt"))?, data);
        let download = || {
            Transfer::parse("pull", "dev:/item.txt", sink.path().to_str().unwrap())
                .unwrap()
                .1
        };
        if size != 0 {
            let corrupt = link(remote.path(), mode, true)?;
            assert!(download().copy(&corrupt).await.is_err());
            assert!(!sink.path().join("item.txt").exists());
        }
        download().copy(&rpc).await?;
        assert_eq!(fs::read(sink.path().join("item.txt"))?, data);
        if size == 0 {
            fs::write(sink.path().join("item.txt"), b"existing")?;
            download().copy(&rpc).await?;
            assert_eq!(fs::read(sink.path().join("item.txt"))?, b"existing");
        }
    }
    Ok(())
}
