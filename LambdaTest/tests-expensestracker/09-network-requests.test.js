/**
 * The Network Requests screen (side menu ▸ Network Requests): every HTTP request variation in the app's
 * NetworkScenario catalog — each URLSession API style, method, status, redirect, payload, header/URL
 * shape, network failure, manual-report API call, concurrency pattern, and the external-host set.
 *
 * Runs one category from its section button, one scenario from its row, then the whole catalog from the
 * Run menu. The spec checks that each run finishes; whether a scenario met its expectation is written to
 * the summary line and to the app's NetworkScenario / NetworkScenarioRun custom events, which is where the
 * per-scenario result belongs — a failed external host should not fail the suite.
 */

const h = require("./helpers");

/** Waits for the summary line to report a finished run; `marker` must also appear in it, when given. */
async function waitForFinished(timeout, marker = "") {
  const summary = await h.byId("network.summary");
  await driver.waitUntil(async () => {
    const text = await summary.getText();
    return text.startsWith("Finished") && text.includes(marker);
  }, {
    timeout,
    interval: 2000,
    timeoutMsg: "The network scenario run did not finish",
  });
  const text = await summary.getText();
  console.log(`[network-requests] ${text.replace(/\n/g, " | ")}`);
  return text;
}

describe("ExpensesTracker: Network Requests", function () {
  this.timeout(900000);

  before(async () => {
    await h.signIn();
    await h.openSideMenu();
    await h.tapId("sidemenu.network");
    await h.expectVisible(h.byId("network.summary"));
  });

  it("runs one category from its section button", async () => {
    await h.tapId("network.section.api");
    await waitForFinished(180000);
  });

  it("runs a single scenario from its row", async () => {
    await h.tapId("network.scenario.api.dataTask.request.completion");
    // The marker keeps this from reading the previous test's "Finished" line.
    const text = await waitForFinished(60000, "api.dataTask.request.completion");
    if (!text.includes("api.dataTask.request.completion matched")) {
      throw new Error(`Expected the scenario to match its expectation, got: ${text}`);
    }
  });

  it("runs every scenario from the Run menu", async () => {
    await h.tapId("network.run");
    await h.tap(h.byLabel("Run All Scenarios"));
    await waitForFinished(600000, "matched expectations");
  });

  it("flushes the harvest", async () => {
    await h.flushHarvest();
  });
});
