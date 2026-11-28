import {
  getDocument,
  GlobalWorkerOptions,
} from "pdfjs-dist/legacy/build/pdf.mjs";
import workerURL from "pdfjs-dist/legacy/build/pdf.worker.min.mjs?url";
GlobalWorkerOptions.workerSrc = workerURL;
export async function showPDF({ blob, stage, tool, group, info, signal }) {
  const data = await blob.arrayBuffer();
  if (signal.aborted) return;
  const task = getDocument({
    data,
    isEvalSupported: false,
    useSystemFonts: true,
    useWasm: false,
  });
  let page = 1,
    currentRender,
    epoch = 0;
  const observer = new ResizeObserver(() => paint());
  signal.addEventListener(
    "abort",
    () => {
      ++epoch;
      observer.disconnect();
      currentRender?.cancel();
      void task.destroy().catch(() => {});
    },
    { once: true },
  );
  const pdf = await task.promise;
  if (signal.aborted) return;
  const pager = group();
  const previous = tool(
    "Previous page",
    "left",
    () => {
      if (page > 1) {
        page--;
        paint();
      }
    },
    pager,
  );
  const status = document.createElement("span");
  status.className = "page-number";
  pager.append(status);
  const next = tool(
    "Next page",
    "right",
    () => {
      if (page < pdf.numPages) {
        page++;
        paint();
      }
    },
    pager,
  );
  const canvas = document.createElement("canvas");
  canvas.className = "pdf-canvas";
  canvas.setAttribute("aria-label", "PDF page preview");
  stage.replaceChildren(canvas);
  info("Pages", String(pdf.numPages));
  async function paint() {
    const id = ++epoch;
    currentRender?.cancel();
    previous.disabled = page === 1;
    next.disabled = page === pdf.numPages;
    status.textContent = `${page} / ${pdf.numPages}`;
    try {
      const pdfPage = await pdf.getPage(page);
      if (id !== epoch || signal.aborted) return;
      const unscaled = pdfPage.getViewport({ scale: 1 });
      const scale = Math.max(
        0.05,
        Math.min(
          (stage.clientWidth - 28) / unscaled.width,
          (stage.clientHeight - 28) / unscaled.height,
        ),
      );
      const pixelRatio = Math.min(devicePixelRatio, 2);
      const vp = pdfPage.getViewport({ scale: scale * pixelRatio });
      const buffer = document.createElement("canvas");
      buffer.width = Math.max(1, Math.ceil(vp.width));
      buffer.height = Math.max(1, Math.ceil(vp.height));
      currentRender = pdfPage.render({ canvas: buffer, viewport: vp });
      await currentRender.promise;
      if (signal.aborted || id !== epoch) return;
      canvas.width = buffer.width;
      canvas.height = buffer.height;
      canvas.style.width = `${buffer.width / pixelRatio}px`;
      canvas.style.height = `${buffer.height / pixelRatio}px`;
      canvas.getContext("2d").drawImage(buffer, 0, 0);
    } catch (error) {
      if (
        id === epoch &&
        !signal.aborted &&
        error.name !== "RenderingCancelledException"
      ) {
        stage.replaceChildren();
        const p = document.createElement("p");
        p.textContent = "Unable to render this PDF page.";
        stage.append(p);
      }
    }
  }
  await paint();
  observer.observe(stage);
}
