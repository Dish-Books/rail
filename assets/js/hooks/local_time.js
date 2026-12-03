export const LocalTime = {
  mounted() {
    this.update();
  },

  updated() {
    this.update();
  },

  update() {
    const at = new Date(this.el.dataset.at);
    if (Number.isNaN(at.getTime())) {
      return;
    }

    const time = at.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit", hour12: true });
    const today = new Date().toDateString() === at.toDateString();

    if (today) {
      this.el.textContent = time;
    } else if (this.el.dataset.format === "date-time") {
      this.el.textContent = `${at.toLocaleDateString([], { month: "short", day: "numeric" })}, ${time}`;
    } else {
      this.el.textContent = "Yest.";
    }
  }
};
