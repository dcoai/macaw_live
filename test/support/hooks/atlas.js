// A second test hook (spec/05 §2, §3), sharing the same local key as Cards.
import { bus } from "/macaw_component/client.js";

const Atlas = {
  mounted() {
    this.off = bus().subscribe(this.el, "hover", (value) => this.el.setAttribute("data-hover", String(value)));
  },
  destroyed() {
    this.off();
  }
};

export default Atlas;
