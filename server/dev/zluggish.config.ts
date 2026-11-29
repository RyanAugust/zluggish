import { defineConfig, envInteger } from '../src/config/index.ts';

export default defineConfig(({ env }) => ({
  storageDir: '../../storage/dev',
  server: { advertisedIp: '127.0.0.1' },
  network: {
    host: '127.0.0.1',
    api: { port: 8787, useCert: true },
    cdn: { port: 8788 },
    web: { port: envInteger(env.ZLUGGISH_WEB_PORT, 8080), publicUrl: 'http://localhost:5173' },
  },
}));
