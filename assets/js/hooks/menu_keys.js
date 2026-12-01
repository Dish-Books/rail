export function calculateNextItem(index, count, key) {
  if (count === 0 || (key !== "ArrowDown" && key !== "ArrowUp")) return null;
  const step = key === "ArrowDown" ? 1 : -1;
  return (index + step + count) % count;
}

export const MenuKeys = {
  mounted() {
    this.el.addEventListener("keydown", (event) => {
      const items = Array.from(this.el.querySelectorAll('[role="menuitem"]'));
      const next = calculateNextItem(items.indexOf(document.activeElement), items.length, event.key);
      if (next === null) return;
      event.preventDefault();
      items[next].focus();
    });
  }
};
