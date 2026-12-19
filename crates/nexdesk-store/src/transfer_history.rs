use rusqlite::{Transaction, TransactionBehavior, params};
use serde::{Deserialize, Serialize};

use crate::{Store, StoreError};

const HISTORY_LIMIT: u16 = 500;

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct TransferHistoryRecord {
    pub timestamp_secs: u64,
    pub direction: String,
    pub file_name: String,
    pub device_id: String,
    pub device_label: String,
    pub size_bytes: u64,
    pub elapsed_secs: u64,
    pub status: String,
    pub local_path: String,
    pub remote_path: String,
}

#[derive(Debug, Eq, PartialEq, Serialize)]
pub struct TransferHistoryEntry {
    pub id: i64,
    #[serde(flatten)]
    pub record: TransferHistoryRecord,
}

impl Store {
    pub fn append_transfer_history(
        &self,
        record: &TransferHistoryRecord,
    ) -> Result<i64, StoreError> {
        if !matches!(record.direction.as_str(), "upload" | "download")
            || !matches!(
                record.status.as_str(),
                "complete" | "skipped" | "partial" | "failed" | "canceled"
            )
            || record.file_name.is_empty()
            || record.device_id.is_empty()
            || [
                (&record.file_name, 255),
                (&record.device_id, 256),
                (&record.device_label, 256),
                (&record.local_path, 4096),
                (&record.remote_path, 960),
            ]
            .iter()
            .any(|(value, limit)| value.len() > *limit || value.contains('\0'))
        {
            return Err(StoreError::Invalid);
        }
        let transaction = Transaction::new_unchecked(&self.db, TransactionBehavior::Immediate)?;
        transaction.execute(
            "INSERT INTO transfer_history
             (timestamp_secs,direction,file_name,device_id,device_label,size_bytes,elapsed_secs,status,local_path,remote_path)
             VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)",
            params![
                record.timestamp_secs,
                record.direction,
                record.file_name,
                record.device_id,
                record.device_label,
                record.size_bytes,
                record.elapsed_secs,
                record.status,
                record.local_path,
                record.remote_path,
            ],
        )?;
        let id = transaction.last_insert_rowid();
        transaction.execute(
            "DELETE FROM transfer_history WHERE id <= (
                SELECT id FROM transfer_history ORDER BY id DESC LIMIT 1 OFFSET ?1
             )",
            [HISTORY_LIMIT],
        )?;
        transaction.commit()?;
        Ok(id)
    }

    pub fn list_transfer_history(
        &self,
        before_id: Option<i64>,
        limit: u16,
    ) -> Result<Vec<TransferHistoryEntry>, StoreError> {
        if before_id.is_some_and(|id| id <= 0) || !(1..=HISTORY_LIMIT).contains(&limit) {
            return Err(StoreError::Invalid);
        }
        let mut statement = self.db.prepare(
            "SELECT id,timestamp_secs,direction,file_name,device_id,device_label,
                    size_bytes,elapsed_secs,status,local_path,remote_path
             FROM transfer_history WHERE (?1 IS NULL OR id < ?1) ORDER BY id DESC LIMIT ?2",
        )?;
        let rows = statement.query_map(params![before_id, limit], |row| {
            Ok(TransferHistoryEntry {
                id: row.get(0)?,
                record: TransferHistoryRecord {
                    timestamp_secs: row.get(1)?,
                    direction: row.get(2)?,
                    file_name: row.get(3)?,
                    device_id: row.get(4)?,
                    device_label: row.get(5)?,
                    size_bytes: row.get(6)?,
                    elapsed_secs: row.get(7)?,
                    status: row.get(8)?,
                    local_path: row.get(9)?,
                    remote_path: row.get(10)?,
                },
            })
        })?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    pub fn transfer_history_count(&self) -> Result<u16, StoreError> {
        Ok(self
            .db
            .query_row("SELECT count(*) FROM transfer_history", [], |row| {
                row.get(0)
            })?)
    }

    pub fn clear_transfer_history(&self) -> Result<(), StoreError> {
        self.db.execute("DELETE FROM transfer_history", [])?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn record() -> TransferHistoryRecord {
        TransferHistoryRecord {
            timestamp_secs: 1_700_000_000,
            direction: "download".into(),
            file_name: "示例文件.txt".into(),
            device_id: "516029521".into(),
            device_label: "书房电脑".into(),
            size_bytes: 2048,
            elapsed_secs: 3,
            status: "complete".into(),
            local_path: "C:/Downloads".into(),
            remote_path: "documents/reports".into(),
        }
    }

    #[test]
    fn read_only_and_lock_contention_are_distinct_and_retry_never_duplicates()
    -> Result<(), Box<dyn std::error::Error>> {
        use std::time::Duration;
        let dir = tempfile::tempdir()?;
        let writer = Store::open_in(dir.path())?;
        let holder = Store::open_in(dir.path())?;
        writer.db.pragma_update(None, "query_only", true)?;
        assert!(
            writer
                .append_transfer_history(&record())
                .unwrap_err()
                .is_read_only()
        );
        writer.db.pragma_update(None, "query_only", false)?;
        let lease = holder.db.unchecked_transaction()?;
        lease.execute("DELETE FROM transfer_history", [])?;
        writer.db.busy_timeout(Duration::from_millis(10))?;
        assert!(
            writer
                .append_transfer_history(&record())
                .unwrap_err()
                .is_busy()
        );
        writer.db.busy_timeout(Duration::from_secs(2))?;
        let worker = std::thread::spawn(move || writer.append_transfer_history(&record()));
        std::thread::sleep(Duration::from_millis(80));
        lease.commit()?;
        worker.join().unwrap()?;
        assert_eq!(holder.transfer_history_count()?, 1);
        Ok(())
    }

    #[test]
    fn history_distinguishes_conflict_outcomes() -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let store = Store::open_in(directory.path())?;
        let mut entry = record();
        for (status, bytes) in [("skipped", 0), ("partial", 2)] {
            entry.status = status.into();
            entry.size_bytes = bytes;
            store.append_transfer_history(&entry)?;
            assert_eq!(store.list_transfer_history(None, 1)?[0].record, entry);
        }
        entry.status = "transferring".into();
        assert!(store.append_transfer_history(&entry).is_err());
        Ok(())
    }

    #[test]
    fn transfer_history_survives_reopen_and_keeps_only_the_newest_rows()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let store = Store::open_in(directory.path())?;
        let mut entry = record();
        let oldest = store.append_transfer_history(&entry)?;
        for _ in 1..HISTORY_LIMIT {
            store.append_transfer_history(&entry)?;
        }
        entry.status = "failed".into();
        entry.elapsed_secs = 5;
        let newest = store.append_transfer_history(&entry)?;
        drop(store);

        let store = Store::open_in(directory.path())?;
        assert_eq!(store.transfer_history_count()?, HISTORY_LIMIT);
        let latest = store.list_transfer_history(None, 2)?;
        assert_eq!(latest[0].id, newest);
        assert_eq!(latest[0].record, entry);
        let remaining = store.list_transfer_history(Some(latest[1].id), HISTORY_LIMIT)?;
        assert_eq!(remaining.len(), usize::from(HISTORY_LIMIT) - 2);
        assert_eq!(remaining.last().map(|row| row.id), Some(oldest + 1));
        assert!(store.list_transfer_history(Some(oldest), 20)?.is_empty());
        store.clear_transfer_history()?;
        assert_eq!(store.transfer_history_count()?, 0);
        drop(store);
        assert!(
            Store::open_in(directory.path())?
                .list_transfer_history(None, HISTORY_LIMIT)?
                .is_empty()
        );
        Ok(())
    }
}
