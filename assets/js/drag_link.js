export const dragData = (origin, href, text) => {
  const url = new URL(href, origin).href;
  return [
    ["text/uri-list", url],
    ["text/plain", text || url]
  ];
};

export const listenForDragLinks = (doc, origin) => {
  doc.addEventListener("dragstart", (event) => {
    const row = event.target.closest?.("[data-drag-href]");
    if (!row) return;
    for (const [type, value] of dragData(origin, row.dataset.dragHref, row.dataset.dragText)) {
      event.dataTransfer.setData(type, value);
    }
    event.dataTransfer.effectAllowed = "link";
  });
};
