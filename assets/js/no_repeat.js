export const blockRepeatClicks = (doc) => {
  doc.addEventListener(
    "click",
    (event) => {
      const button = event.target.closest?.("button[data-no-repeat]");
      if (!button?.classList.contains("phx-click-loading")) return;
      event.preventDefault();
      event.stopPropagation();
    },
    true
  );
};
