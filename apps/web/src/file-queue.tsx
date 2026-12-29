import { File, CloudUpload, X } from "lucide-react";
import { useState } from "react";

export function sizeLabel(bytes: number) {
  if (bytes < 1024) return bytes + " B";
  if (bytes < 1024 * 1024) return (bytes / 1024).toFixed(1) + " KB";
  return (bytes / 1024 / 1024).toFixed(1) + " MB";
}
export function Queue({
  files,
  choose,
  disabled = false,
}: {
  files: File[];
  choose?: (files: File[]) => void;
  disabled?: boolean;
}) {
  const [error, fail] = useState("");
  function add(incoming: FileList | null) {
    fail("");
    if (incoming && !disabled) choose?.([...files, ...incoming]);
  }
  return (
    <>
      {choose && (
        <label
          className="drop-zone"
          onDragOver={(e) => e.preventDefault()}
          onDrop={(e) => {
            e.preventDefault();
            e.stopPropagation();
            if (
              Array.from(e.dataTransfer.items).some(
                (item) => item.webkitGetAsEntry?.()?.isDirectory,
              )
            ) {
              fail("请单独选择文件，或使用目录上传。");
              return;
            }
            add(e.dataTransfer.files);
          }}
        >
          <CloudUpload />
          <strong>拖放文件或点击选择</strong>
          <input
            type="file"
            multiple
            disabled={disabled}
            aria-label="选择待发送文件"
            onChange={(e) => {
              add(e.currentTarget.files);
              e.currentTarget.value = "";
            }}
          />
        </label>
      )}
      {error && <div role="alert">{error}</div>}
      {files.map((file, index) => (
        <div className="entry queue-item" key={index}>
          <File />
          <span>{file.name}</span>
          <small>{sizeLabel(file.size)}</small>
          {choose && (
            <button
              type="button"
              disabled={disabled}
              className="plain square"
              aria-label={"移除 " + file.name}
              onClick={() => choose(files.filter((_, i) => i !== index))}
            >
              <X />
            </button>
          )}
        </div>
      ))}
    </>
  );
}
