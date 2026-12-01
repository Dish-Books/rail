export const JumpToLine = {
  mounted() {
    this.el.addEventListener("click", () => {
      document.getElementById(this.el.dataset.target)?.scrollIntoView({ block: "center", behavior: "smooth" });
    });
  }
};
