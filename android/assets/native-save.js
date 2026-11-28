// Kept in this page's closure. Java pulls at most one small chunk after the Save As picker returns.
(() => {
  let pending = null;
  window.openWalkthroughSave = (blob, name) => {
    if (!(blob instanceof Blob) || pending) return;
    pending = blob;
    if (window.prompt('openwalkthrough:save', JSON.stringify({ name, size: blob.size })) !== 'ok') pending = null;
  };
  window.openWalkthroughSaveDone = () => { pending = null; };
  window.openWalkthroughReadChunk = (offset, size) => {
    if (!pending || size > 96 * 1024 || offset < 0) return;
    const blob = pending;
    const reader = new FileReader();
    reader.onload = () => {
      if (pending === blob) window.prompt('openwalkthrough:chunk', reader.result.split(',')[1]);
    };
    reader.onerror = () => { if (pending === blob) window.prompt('openwalkthrough:read-error'); };
    reader.readAsDataURL(blob.slice(offset, offset + size));
  };
})();
