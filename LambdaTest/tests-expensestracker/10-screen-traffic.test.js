/**
 * Per-screen HTTP traffic for view attribution (NR-663461).
 *
 * Every screen sends a fixed set of requests when it appears (ScreenTraffic.swift in the app), tagged with
 * an X-ExpensesTracker-Screen header the agent records on each MobileRequest / MobileRequestError. This spec
 * visits every UIKit and SwiftUI screen once, in a fixed order, and waits on each long enough for its
 * traffic to finish, so runs can be compared with each other. Afterwards, in NRDB, `currentView` should
 * match the screen header except for the two deliberate edge cases (the App Launch requests sent before
 * any view, and the Splash request that finishes after the Splash has gone):
 *
 *   SELECT count(*) FROM MobileRequest, MobileRequestError WHERE `X-ExpensesTracker-Screen` IS NOT NULL
 *     FACET `X-ExpensesTracker-Screen`, currentView SINCE 1 hour ago
 *
 * The waits are pauses rather than conditions because nothing on screen shows the traffic finishing — by
 * design, since the screens must not change for it. Each is longer than its screen's slowest call (the
 * Expense tab's 2 s timeout, the Splash's 3 s delay, the 1 MB jsonplaceholder /photos on the Dashboard).
 */

const h = require("./helpers");

const SETTLE_MS = 5000;

const settle = (ms = SETTLE_MS) => driver.pause(ms);

describe("ExpensesTracker: per-screen traffic", function () {
  this.timeout(600000);

  it("sends App Launch and Splash traffic, then reaches the login screen", async () => {
    // The Splash request outlives the Splash itself; this wait covers it finishing on the next screen.
    const login = await h.byId("login.email");
    const home = await h.byId("home.menu");
    await driver.waitUntil(async () => (await login.isDisplayed()) || (await home.isDisplayed()), {
      timeout: 30000,
      timeoutMsg: "Neither the login screen nor Home appeared after the splash",
    });
    await settle();

    // A local run can still be signed in; signing out keeps the screen order the same as a fresh install.
    if (await home.isDisplayed()) {
      await h.tapId("home.logout");
      await h.tapAlertButton("Yes");
      await h.waitForLogin();
      await settle();
    }
  });

  it("visits Forgot Password and Registration", async () => {
    await h.tap(h.byLabel("Forgot password?"));
    await h.expectVisible(h.byId("forgot.email"));
    await settle();
    await driver.back();
    await h.waitForLogin();
    await settle(3000);

    await h.tap(h.byLabel("Don't have an account? | SIGNUP"));
    await h.expectVisible(h.byId("register.name"));
    await settle();
    await h.tap(h.byLabel("Already have an account? sign in here"));
    await h.waitForLogin();
    await settle(3000);
  });

  it("signs in to Home and the Dashboard", async () => {
    await h.fillLogin(h.TEST_EMAIL, h.TEST_PASSWORD);
    await h.waitForHome();
    await h.expectVisible(h.byId("dashboard.balance"));
    await settle(8000);
  });

  it("visits the Income and Expense tabs", async () => {
    await h.selectTab("Income");
    await h.expectVisible(h.byId("income.total"));
    await settle();

    await h.selectTab("Expense");
    await h.expectVisible(h.byId("expense.total"));
    await settle(7000);
  });

  it("opens the side menu and the test menu", async () => {
    await h.openSideMenu();
    await settle();
    await h.tapId("home.menu");
    await h.byId("sidemenu.dashboard").waitForDisplayed({ timeout: 5000, reverse: true });

    await h.openTestMenu();
    await settle(3000);
    await h.dismissSheet();
  });

  it("opens the Add Record and Update Record editors", async () => {
    await h.selectTab("Dashboard");
    await h.tapId("dashboard.add");
    await h.tap(h.byLabel("Add income"));
    await h.expectVisible(h.byId("editor.amount"));
    await settle();
    await h.tap(h.byLabel("Cancel"));

    await h.selectTab("Income");
    await h.tap(h.byId("record.income.Salary"));
    await h.expectVisible(h.byLabel("Edit income"));
    await settle();
    await h.tap(h.byLabel("Cancel"));
  });

  it("visits the Network Requests screen", async () => {
    await h.openSideMenu();
    await h.tapId("sidemenu.network");
    await h.expectVisible(h.byId("network.summary"));
    await settle();
    await driver.back();
    await h.waitForHome();
  });

  it("visits every SwiftUI screen", async () => {
    await h.tapId("home.swiftui");
    await h.expectVisible(h.byId("swiftui.total"));
    await settle();

    await h.tap(h.byId("swiftui.expense.Groceries"));
    await h.expectVisible(h.byId("swiftui.detail.amount"));
    await settle(6000);
    await driver.back();
    await h.expectVisible(h.byId("swiftui.total"));

    await h.tapId("swiftui.add");
    await h.expectVisible(h.byId("swiftui.add.save"));
    await settle();
    await h.tap(h.byLabel("Cancel"));
    await h.expectVisible(h.byId("swiftui.total"));

    await h.tapId("swiftui.close");
    await h.waitForHome();
  });

  it("flushes the harvest", async () => {
    await h.flushHarvest();
  });
});
