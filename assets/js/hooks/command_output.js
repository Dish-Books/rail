const MARGIN = 4;

export function atEnd({ scrollHeight, scrollTop, clientHeight }) {
  return scrollHeight - scrollTop - clientHeight <= MARGIN;
}

export function scrollTopFor({ scrollHeight }, following, place) {
  return following ? scrollHeight : place;
}

export const CommandOutput = {
  mounted() {
    this.following = true;
    this.place = 0;
    this.el.scrollTop = scrollTopFor(this.el, this.following, this.place);

    this.onScroll = () => {
      this.following = atEnd(this.el);
      this.place = this.el.scrollTop;
    };

    this.el.addEventListener("scroll", this.onScroll);
  },

  updated() {
    this.el.scrollTop = scrollTopFor(this.el, this.following, this.place);
  },

  destroyed() {
    this.el.removeEventListener("scroll", this.onScroll);
  }
};
