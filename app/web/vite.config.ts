import { defineConfig } from "vite";

// Served from the nanoui WKWebView with a custom/file scheme, so every URL must
// be relative. `public/` holds the vendored KTX2/basis transcoders and is copied
// verbatim into `dist/`.
export default defineConfig({
  base: "./",
  publicDir: "public",
  build: {
    outDir: "dist",
    assetsDir: "assets",
    target: "es2022",
    sourcemap: false,
    assetsInlineLimit: 4096,
    chunkSizeWarningLimit: 600,
    emptyOutDir: true,
    rolldownOptions: {
      output: {
        codeSplitting: {
          groups: [
            {
              name: "babylon-core",
              test: /node_modules[\\/]@babylonjs[\\/]core[\\/]/,
              priority: 3,
            },
            {
              name: "babylon-loaders",
              test: /node_modules[\\/]@babylonjs[\\/]loaders[\\/]/,
              priority: 2,
            },
            {
              name: "babylon-inspector",
              test: /node_modules[\\/]@babylonjs[\\/]inspector[\\/]/,
              priority: 2,
            },
          ],
        },
        comments: { legal: false },
      },
    },
  },
  server: {
    port: 5178,
    strictPort: true,
  },
  preview: {
    port: 5179,
  },
});
