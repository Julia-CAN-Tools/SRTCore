import { chromium } from "playwright";
import assert from "node:assert/strict";
import { preview } from "vite";
const server = await preview({
  preview: { host: "127.0.0.1", port: 4189, strictPort: true },
});
const browser = await chromium.launch({ executablePath: process.env.CHROME });
try {
  const page = await browser.newPage();
  page.setDefaultTimeout(18000);
  const errors = [];
  page.on("pageerror", (err) => {
    console.error(err);
    errors.push(err);
  });
  const click = (name) =>
    page.getByRole("button", { name, exact: true }).first().click();
  const show = async (url, label) => {
    await page.goto(url);
    await page.waitForTimeout(1800);
    console.log(label, (await page.locator("body").innerText()).slice(0, 380));
    await page.screenshot({
      path: "/tmp/studio-" + label + ".png",
      fullPage: true,
    });
  };
  if (!process.env.ONLYLIVE) {
    for (const [width, height] of [
      [1440, 900],
      [1280, 720],
      [390, 844],
    ]) {
      await page.setViewportSize({ width, height });
      await show("http://127.0.0.1:4189/?demo=drone", String(width));
      assert(
        await page.evaluate(
          () => document.documentElement.scrollWidth <= innerWidth,
        ),
      );
      await click("Freeze");
      await click("Resume");
    }
    await page.setViewportSize({ width: 1280, height: 800 });
    for (const scenario of ["offline", "stale", "complete"]) {
      await show(
        "http://127.0.0.1:4189/?demo=drone&scenario=" + scenario,
        scenario,
      );
      await page
        .getByText(
          { offline: /Disconnected/, stale: /Stale/, complete: /Complete/ }[
            scenario
          ],
        )
        .first()
        .waitFor();
    }
    await show("http://127.0.0.1:4189/?demo=arm", "arm");
    await click("Engineering");
    await click("Resize");
    await page.reload();
    await click("Engineering");
    await page.locator("section.wide").waitFor();
    await click("Restore defaults");
    await click("Overview");
    await click("Record");
    await page.waitForTimeout(1600);
    await page.reload();
    await page
      .getByText(/Recovery copy/)
      .first()
      .waitFor();
    page.once("dialog", (d) => d.accept());
    await click("Delete copy");
    await click("Record");
    await page.waitForTimeout(800);
    const download = page.waitForEvent("download");
    await click("Save recording");
    const path = await (await download).path();
    await page.locator("input[type=file]").first().setInputFiles(path);
    await click("Play");
    await click("Step");
    await page.locator("input[type=file]").last().setInputFiles(path);
    await click("Remove");
    assert.equal(await page.locator("fieldset").count(), 0);
    await page.goto("http://127.0.0.1:4189/?demo=drone&scenario=gap");
    await page.getByText(/1 gaps/).waitFor();
    await page.goto("http://127.0.0.1:4189/?demo=drone&scenario=missing");
    await page.getByText("Pose unavailable").waitFor();
  }
  if (process.env.INTEGRATION) {
    await show("http://127.0.0.1:8072", "fixture");
    await click("Start");
    await click("Stop");
    const desired =
      (await page.getByLabel("Requested gain").inputValue()) === "2.3"
        ? "1.7"
        : "2.3";
    await page.getByLabel("Requested gain").fill(desired);
    await click("Apply");
    await page
      .getByText("Observed gain " + desired, { exact: false })
      .waitFor();
    await show("http://127.0.0.1:8071", "live");
    if (process.env.MULTI) {
      await page
        .locator("section.metric")
        .first()
        .getByText("2.00 m")
        .waitFor();
      await page.getByLabel("Endpoint").selectOption("second");
      await page
        .locator("section.metric")
        .first()
        .getByText("3.00 m")
        .waitFor();
    }
    await click("Freeze");
    await click("Resume");
    await click("Diagnostics");
    console.log(await page.locator("dl").innerText());
    const other = await browser.newPage();
    await other.goto("http://127.0.0.1:8071");
    await other.locator("section.metric").first().waitFor();
    await other.close();
  }
  assert.equal(errors.length, 0);
} finally {
  await browser.close();
  await server.close();
}
