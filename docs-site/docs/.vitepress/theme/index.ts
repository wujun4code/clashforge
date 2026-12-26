import DefaultTheme from "vitepress/theme";
import type { Theme } from "vitepress";
import HyperVBuilder from "./components/HyperVBuilder.vue";
import "./custom.css";

const theme: Theme = {
  extends: DefaultTheme,
  enhanceApp({ app }) {
    app.component("HyperVBuilder", HyperVBuilder);
  }
};

export default theme;
