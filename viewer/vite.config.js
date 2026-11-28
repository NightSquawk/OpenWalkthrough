import { defineConfig } from "vite";
import { readFileSync, statSync } from "node:fs";
const text = (path) => readFileSync(new URL(path, import.meta.url), "utf8");
export default defineConfig({
  base: "./",
  define: {
    __EXAMPLE_SIZES__: JSON.stringify(
      ["Living room.glb", "Floor plan.pdf"].map(
        (name) =>
          statSync(new URL("./public/example/" + name, import.meta.url)).size,
      ),
    ),
  },
  build: { target: "es2022", chunkSizeWarningLimit: 1150 },
  plugins: [
    {
      name: "distribution-notices",
      generateBundle() {
        const components = [
          ["Three.js", "./node_modules/three/LICENSE"],
          [
            "PDF.js — Copyright 2024 Mozilla Foundation",
            "./node_modules/pdfjs-dist/LICENSE",
          ],
          ["core-js included by PDF.js", "./licenses/core-js-3.51.0.txt"],
          [
            "Inter — Latin variable font",
            "./node_modules/@fontsource-variable/inter/LICENSE",
          ],
          ["Vite runtime notices", "./node_modules/vite/LICENSE.md"],
        ];
        this.emitFile({
          type: "asset",
          fileName: "THIRD-PARTY-NOTICES.txt",
          source: components
            .map(([name, path]) => `${name}\n\n${text(path)}`)
            .join("\n\n----------------------------------------\n\n"),
        });
      },
    },
  ],
});
