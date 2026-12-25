import tailwind from "@tailwindcss/vite";
export default {
  plugins: [tailwind()],
  server: {
    host: "127.0.0.1",
    proxy: {
      "/api": {
        target: "http://127.0.0.1:8071",
        ws: true,
        changeOrigin: true,
        rewriteWsOrigin: true,
      },
    },
  },
};
