import { chromium } from "playwright";
import assert from "node:assert/strict";
const browser = await chromium.launch({ executablePath: process.env.CHROME });
try {
  const page = await browser.newPage();
  await page.goto("http://127.0.0.1:8073/");
  const button = (name) => page.getByRole("button", { name, exact: true });
  const clock = async () =>
    parseFloat(await page.locator(".tools strong").last().innerText());
  await page
    .getByText(/^(Running|Stopped|Complete)$/)
    .first()
    .waitFor();
  if (await button("Stop").isEnabled()) await button("Stop").click();
  if ((await clock()) > 0) {
    page.once("dialog", (d) => d.accept());
    await button("Reset").click();
    await page.getByText("0.00 s", { exact: true }).waitFor();
  }
  await button("Start").click();
  await page.waitForTimeout(1200);
  await button("Stop").click();
  await page.getByText("Stopped", { exact: true }).waitFor();
  const t = await clock();
  assert(t > 0);
  await page.waitForTimeout(1100);
  assert.equal(await clock(), t);
  await button("Start").click();
  await page.waitForTimeout(600);
  await button("Stop").click();
  await page.getByText("Stopped", { exact: true }).waitFor();
  assert((await clock()) > t);
  page.once("dialog", (d) => d.accept());
  await button("Reset").click();
  await page.getByText("0.00 s", { exact: true }).waitFor();
  assert.equal(await clock(), 0);
  console.log("Stopped at", t, "and verified hold, resume and reset");
} finally {
  await browser.close();
}
