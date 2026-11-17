// A test hook (spec/05 §2, §3): it shares the pointer's domain value on its component's
// one local key, and leaves the bus with its element.
import { bus } from "/macaw_component/client.js";

export default {
  mounted() {
    this.off = bus().subscribe(this.el, "hover", (value, from) => {
      if (from !== this.el) this.el.setAttribute("data-hover", String(value));
    });
  },
  destroyed() {
    this.off();
  }
};
