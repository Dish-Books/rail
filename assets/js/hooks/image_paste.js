const IMAGE_TYPES = ["image/png", "image/jpeg", "image/gif", "image/webp"];

export function pastedImages(fileList) {
  return Array.from(fileList ?? []).filter((file) => IMAGE_TYPES.includes(file.type));
}

export function listenForPastedImages(hook) {
  hook.el.addEventListener("paste", (event) => {
    const files = pastedImages(event.clipboardData?.files);
    if (files.length === 0 || hook.el.disabled || hook.el.readOnly) return;

    event.preventDefault();
    hook.uploadTo(hook.el.form, hook.el.dataset.uploadName, files);
  });
}

export const ImagePaste = {
  mounted() {
    listenForPastedImages(this);
  }
};
