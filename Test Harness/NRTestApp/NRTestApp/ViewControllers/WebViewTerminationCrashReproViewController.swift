//
//  WebViewTerminationCrashReproViewController.swift
//  NRTestApp
//
//  Releases a hidden web view from its evaluateJavaScript: completion while its WebContent
//  process is killed, with the agent's WKWebView instrumentation on. The agent's
//  -[WKWebView dealloc] replacement in NRMAWKWebViewInstrumentation.m explains the crash.
//
//  Use the iOS 26.5 simulator. There, without the fix, these steps crash every time (EXC_BAD_ACCESS
//  in WebPageProxy::resetStateAfterProcessTermination); with it, the app survives. They don't
//  crash, fix or no fix, on the iOS 18.5, 26.0 or 26.3.1 simulators, nor on iOS 27, where WebKit
//  null-checks the page client. The unit test
//  NRMAWKWebViewInstrumentationTests.testObjectsAutoreleasedDuringDeallocOutliveTheDealloc
//  covers the agent's part on any runtime. The repro signals the WebContent process directly,
//  which works on the simulator but not on a device.
//
//  Headless:
//    xcrun simctl launch --console <sim> com.newrelic.NRApp.bitcode -RunWebViewDeallocCrashRepro
//  Prints "WebViewDeallocRepro: SURVIVED" if the app outlives the killed process.
//

import UIKit
#if os(iOS)
import WebKit

final class WebViewTerminationCrashRepro: NSObject {
    // The only strong reference to the web view besides the completion handler, as in the
    // reporter's code (and Prebid Mobile's UserAgentService).
    private var webViews: [WKWebView] = []
    private let log: (String) -> Void

    init(log: @escaping (String) -> Void) {
        self.log = log
    }

    // The image that implements -[WKWebView dealloc]: "NewRelic" when the agent's WKWebView
    // instrumentation is installed, "WebKit" when it isn't (and the repro proves nothing).
    static func deallocImage() -> String {
        guard let method = class_getInstanceMethod(WKWebView.self, NSSelectorFromString("dealloc")) else { return "?" }
        var info = Dl_info()
        guard dladdr(unsafeBitCast(method_getImplementation(method), to: UnsafeRawPointer.self), &info) != 0,
              let path = info.dli_fname else { return "?" }
        return (String(cString: path) as NSString).lastPathComponent
    }

    func run(completion: @escaping (Bool) -> Void) {
        log("WebViewDeallocRepro: starting; -[WKWebView dealloc] is implemented in \(Self.deallocImage())")

        // A hidden web view that never loads a page, as in the reporter's code.
        let webView = WKWebView()
        webViews.append(webView)
        weak var weakWebView = webView

        // Reads the user agent, but only after busy-waiting, so the call is still pending in
        // the WebContent process when it is stopped and killed below.
        let script = "(function(){var end=Date.now()+5000;while(Date.now()<end){}return navigator.userAgent})()"

        // Captures webView strongly, exactly as the reporter's code does, so the web view is
        // deallocated as WebKit fails the call, before it resets the page that used the
        // dead process.
        webView.evaluateJavaScript(script) { [weak self] _, error in
            self?.log("WebViewDeallocRepro: evaluateJavaScript failed (\(error.map { "\($0)" } ?? "no error")); releasing the web view")
            self?.webViews.removeAll { $0 == webView }
            DispatchQueue.main.async {
                self?.log("WebViewDeallocRepro: web view deallocated: \(weakWebView == nil)")
            }
        }

        waitForWebContentProcess(of: webView, deadline: Date().addingTimeInterval(10), completion: completion)
    }

    // evaluateJavaScript: launches the web view's WebContent process; wait for its pid.
    private func waitForWebContentProcess(of webView: WKWebView, deadline: Date, completion: @escaping (Bool) -> Void) {
        // SPI, test app only: the pid of the web view's WebContent process.
        let pid = (webView.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value ?? 0
        if pid > 0 {
            terminate(pid: pid, completion: completion)
            return
        }
        guard Date() < deadline else {
            log("WebViewDeallocRepro: the WebContent process never launched")
            completion(false)
            return
        }
        // Check again on the next turn of the main queue: stop the process as early in its
        // launch as possible.
        DispatchQueue.main.async { [weak self, weak webView] in
            guard let self, let webView else { return }
            self.waitForWebContentProcess(of: webView, deadline: deadline, completion: completion)
        }
    }

    private func terminate(pid: pid_t, completion: @escaping (Bool) -> Void) {
        // Stop the process while the call is pending, then kill it. In the field, iOS
        // suspends the process and later reclaims it while the app is in the background.
        // Signalling it from the app works on the simulator, not on a device.
        log("WebViewDeallocRepro: WebContent pid \(pid); stopping it")
        guard kill(pid, SIGSTOP) == 0 else {
            log("WebViewDeallocRepro: SIGSTOP failed (errno \(errno)); run this on a simulator")
            completion(false)
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.log("WebViewDeallocRepro: killing WebContent pid \(pid)")
            kill(pid, SIGKILL)

            // The crash, when it happens, comes as WebKit handles the closed connection.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                self?.log("WebViewDeallocRepro: SURVIVED - the app is still running after the WebContent process was killed")
                completion(true)
            }
        }
    }
}

final class WebViewTerminationCrashReproViewController: UIViewController {
    private let statusLabel = UILabel()
    private let runButton = UIButton(type: .system)
    private var repro: WebViewTerminationCrashRepro?

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "WKWebView #1030 Repro"
        view.backgroundColor = .systemBackground

        let explanation = UILabel()
        explanation.numberOfLines = 0
        explanation.font = .preferredFont(forTextStyle: .footnote)
        explanation.text = """
        GitHub #1030: release a hidden web view from its evaluateJavaScript completion \
        while its WebContent process is killed. Use the iOS 26.5 simulator: without the \
        fix the app crashes in WebPageProxy::resetStateAfterProcessTermination; with it, \
        the status below reads SURVIVED.
        """

        statusLabel.numberOfLines = 0
        statusLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        statusLabel.text = "Not run"
        statusLabel.accessibilityIdentifier = "webViewReproStatus"

        runButton.setTitle("Run repro", for: .normal)
        runButton.accessibilityIdentifier = "webViewReproRun"
        runButton.addTarget(self, action: #selector(runTapped), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [explanation, runButton, statusLabel])
        stack.axis = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
        ])
    }

    @objc private func runTapped() {
        runButton.isEnabled = false
        statusLabel.text = ""
        let repro = WebViewTerminationCrashRepro { [weak self] line in
            NSLog("[NRTestApp] %@", line)
            self?.statusLabel.text = (self?.statusLabel.text ?? "") + line + "\n"
        }
        self.repro = repro
        repro.run { [weak self] _ in
            self?.runButton.isEnabled = true
            self?.repro = nil
        }
    }
}
#endif
