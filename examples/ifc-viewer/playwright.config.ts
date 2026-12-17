import { defineConfig } from '@playwright/test'

// CI runs the real-model smoke (e2e/deployed-real-model.pw.ts) against a build with the hosted base path
// (SLOPIFC_SITE_BASE=/viewer/, PLAYWRIGHT_BASE_URL=http://127.0.0.1:4173/viewer/).
// `vite preview` serves that build under the same prefix as the Worker.
const baseURL = process.env.PLAYWRIGHT_BASE_URL ?? 'http://127.0.0.1:4173/'

export default defineConfig({
  testDir: './e2e',
  testMatch: '*.pw.ts',
  outputDir: process.env.PLAYWRIGHT_OUTPUT_DIR ?? './test-results',
  workers: 1,
  forbidOnly: !!process.env.CI,
  timeout: 90_000,
  expect: { timeout: 15_000 },
  use: {
    browserName: 'chromium',
    channel: process.env.PLAYWRIGHT_CHANNEL,
    baseURL,
    viewport: { width: 1440, height: 900 },
    trace: 'retain-on-failure',
    screenshot: 'only-on-failure',
    launchOptions: { args: ['--use-angle=swiftshader', '--enable-unsafe-swiftshader'] },
    // SwiftShader pays Outline's second scene pass in software on every test.
    // Pin Shaded as the stored display choice; display-default.pw.ts opts out.
    storageState: {
      cookies: [],
      origins: [{ origin: new URL(baseURL).origin, localStorage: [{ name: 'slopifc.viewer.displayMode', value: 'shaded' }] }],
    },
  },
  webServer: {
    command: `bun run preview --host 127.0.0.1 --port ${new URL(baseURL).port || '4173'} --strictPort`,
    url: baseURL,
    reuseExistingServer: false,
    timeout: 30_000,
  },
})
