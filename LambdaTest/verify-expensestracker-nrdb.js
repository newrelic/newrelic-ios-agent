#!/usr/bin/env node
/**
 * Checks NRDB for the HTTP traffic the ExpensesTracker LambdaTest suite generated (NR-663461).
 *
 * The app tags each request with tracked headers the agent records on MobileRequest / MobileRequestError:
 * X-ExpensesTracker-Screen (the screen that sent it, from ScreenTraffic.swift) and
 * X-ExpensesTracker-Scenario (the call or Network Requests scenario). This script queries NerdGraph after the
 * suite and reports:
 *
 *   1. coverage  — every screen in SCREENS sent requests that reached NRDB. Fails the run when one is missing.
 *   2. attribution — for each screen, the currentView values the agent stamped. A screen whose events never
 *      carry one of its EXPECTED_VIEWS is reported; with --strict it also fails the run.
 *   3. scenarios — how many Network Requests scenarios arrived, against the NetworkScenario custom events.
 *
 * Environment:
 *   NR_USER_API_KEY   user key for the account the app reports to (required; the script skips without it)
 *   NR_ACCOUNT_ID     that account's id (required)
 *   NR_GRAPHQL_URL    default https://staging-api.newrelic.com/graphql, since the app reports to staging
 *   ET_SINCE          NRQL SINCE clause value, default "2 hours ago" (CI passes the job's start time)
 *   ET_WAIT_MINUTES   how long to keep polling for late-arriving events, default 10
 *
 *   node LambdaTest/verify-expensestracker-nrdb.js [--strict]
 */

// The ViewName raw values (ExpensesTracker/Navigation/ViewName.swift) plus the pre-first-view sender.
const SCREENS = [
  "App Launch",
  "Splash",
  "Login",
  "Registration",
  "Forgot Password",
  "Home",
  "Dashboard",
  "Income",
  "Expense",
  "Add Record",
  "Update Record",
  "Side Menu",
  "New Relic Test Menu",
  "Network Requests",
  "SwiftUI Expense List",
  "SwiftUI Expense Detail",
  "SwiftUI Add Expense",
];

// The currentView values that count as the sending screen. UIKit screens are tracked automatically under
// their view controller class; the side menu reports itself by name; Home is a container, so its requests
// land on whichever tab is showing. The App Launch, Splash and test-menu entries are the deliberate edge
// cases and are not judged.
const EXPECTED_VIEWS = {
  Login: ["LoginViewController", "Login"],
  Registration: ["RegistrationViewController", "Registration"],
  "Forgot Password": ["ForgotPasswordViewController", "Forgot Password"],
  Home: ["HomeViewController", "DashboardViewController", "IncomeViewController", "ExpenseViewController", "Home"],
  Dashboard: ["DashboardViewController", "Dashboard"],
  Income: ["IncomeViewController", "Income"],
  Expense: ["ExpenseViewController", "Expense"],
  "Add Record": ["RecordEditorViewController", "Add Record"],
  "Update Record": ["RecordEditorViewController", "Update Record"],
  "Side Menu": ["SideMenuViewController", "Side Menu"],
  "Network Requests": ["NetworkRequestsViewController", "Network Requests"],
  "SwiftUI Expense List": ["ExpenseListScreen", "SwiftUISectionView", "SwiftUI Expense List"],
  "SwiftUI Expense Detail": ["ExpenseDetailScreen", "SwiftUI Expense Detail"],
  "SwiftUI Add Expense": ["AddExpenseScreen", "SwiftUI Add Expense"],
};

const SCREEN = "`X-ExpensesTracker-Screen`";
const SCENARIO = "`X-ExpensesTracker-Scenario`";

const apiKey = process.env.NR_USER_API_KEY;
const accountId = Number(process.env.NR_ACCOUNT_ID);
const endpoint = process.env.NR_GRAPHQL_URL || "https://staging-api.newrelic.com/graphql";
const since = process.env.ET_SINCE || "2 hours ago";
const waitMinutes = Number(process.env.ET_WAIT_MINUTES || 10);
const strict = process.argv.includes("--strict");

async function nrql(query) {
  const response = await fetch(endpoint, {
    method: "POST",
    headers: { "Content-Type": "application/json", "API-Key": apiKey },
    body: JSON.stringify({
      query: "query($id: Int!, $nrql: Nrql!) { actor { account(id: $id) { nrql(query: $nrql) { results } } } }",
      variables: { id: accountId, nrql: query },
    }),
  });
  if (!response.ok) {
    throw new Error(`NerdGraph returned HTTP ${response.status}: ${await response.text()}`);
  }
  const body = await response.json();
  if (body.errors) {
    throw new Error(`NerdGraph error: ${JSON.stringify(body.errors)}`);
  }
  return body.data.actor.account.nrql.results;
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** screen → { currentView → count }, polled until every screen has arrived or the wait runs out. */
async function attributionByScreen() {
  const query =
    `SELECT count(*) FROM MobileRequest, MobileRequestError WHERE ${SCREEN} IS NOT NULL ` +
    `FACET ${SCREEN}, currentView SINCE ${since} LIMIT MAX`;
  const deadline = Date.now() + waitMinutes * 60000;
  for (;;) {
    const table = {};
    for (const row of await nrql(query)) {
      const [screen, view] = row.facet;
      table[screen] = table[screen] || {};
      table[screen][view || "(none)"] = row.count;
    }
    const missing = SCREENS.filter((screen) => !table[screen]);
    if (missing.length === 0 || Date.now() > deadline) return { table, missing };
    console.log(`Waiting for ${missing.length} screen(s) to arrive: ${missing.join(", ")}`);
    await sleep(30000);
  }
}

async function main() {
  if (!apiKey || !accountId) {
    console.log("NR_USER_API_KEY / NR_ACCOUNT_ID not set; skipping the NRDB check.");
    return;
  }

  const { table, missing } = await attributionByScreen();
  let failed = false;

  console.log(`\nMobileRequest + MobileRequestError by sending screen (SINCE ${since}):`);
  const unattributed = [];
  for (const screen of SCREENS) {
    const views = table[screen];
    if (!views) {
      console.log(`  ✖ ${screen}: no events`);
      continue;
    }
    const total = Object.values(views).reduce((sum, count) => sum + count, 0);
    const breakdown = Object.entries(views)
      .sort((a, b) => b[1] - a[1])
      .map(([view, count]) => `${view}=${count}`)
      .join(", ");
    const expected = EXPECTED_VIEWS[screen];
    const attributed = !expected || Object.keys(views).some((view) => expected.includes(view));
    if (!attributed) unattributed.push(screen);
    console.log(`  ${attributed ? "✓" : "⚠"} ${screen}: ${total} event(s) — currentView ${breakdown}`);
  }

  if (missing.length) {
    console.log(`\n✖ No requests reached NRDB from: ${missing.join(", ")}`);
    failed = true;
  }
  if (unattributed.length) {
    console.log(`\n⚠ Never attributed to their own view: ${unattributed.join(", ")}`);
    if (strict) failed = true;
  }

  const [scenarioRequests] = await nrql(
    `SELECT uniqueCount(${SCENARIO}) AS 'scenarios' FROM MobileRequest, MobileRequestError ` +
      `WHERE ${SCENARIO} IS NOT NULL AND ${SCREEN} IS NULL SINCE ${since}`
  );
  const [scenarioEvents] = await nrql(
    `SELECT uniqueCount(scenario) AS 'scenarios' FROM NetworkScenario SINCE ${since}`
  );
  console.log(
    `\nNetwork Requests scenarios: ${scenarioEvents.scenarios} run, ${scenarioRequests.scenarios} with a tagged ` +
      "request in NRDB (URL-only APIs, WKWebView and most manual-API scenarios cannot carry the header)."
  );

  if (failed) process.exit(1);
}

main().catch((error) => {
  console.error(error);
  process.exit(1);
});
