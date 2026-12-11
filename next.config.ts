import type { NextConfig } from "next";
const nextConfig: NextConfig = {
  async headers() {
    return [{
      source: "/account/:path*",
      headers: [{ key: "Cache-Control", value: "private, no-store" }],
    }];
  },
};
export default nextConfig;
