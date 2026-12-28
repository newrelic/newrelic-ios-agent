//
//  WebViewController.swift
//  NRTestApp
//
//  Created by Mike Bruin on 1/13/23.
//

import UIKit
#if os(iOS)
import WebKit

class WebViewController: UIViewController {
    static let defaultURLString = "https://www.newrelic.com"

    let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())

    // Address bar. The browser agent's LambdaTest webview spec
    // (newrelic-browser-agent tests/webview-specs/ios/index.e2e.js) finds the first
    // XCUIElementTypeTextField, clears it, pastes a test-page URL and taps the keyboard's
    // "Return" key, so this must stay the only text field on screen with the default return key.
    let addressBar: UITextField = {
        let textField = UITextField()
        textField.borderStyle = .roundedRect
        textField.placeholder = "Enter a URL"
        textField.text = WebViewController.defaultURLString
        textField.keyboardType = .URL
        textField.autocapitalizationType = .none
        textField.autocorrectionType = .no
        textField.clearButtonMode = .whileEditing
        textField.accessibilityIdentifier = "webview_address_bar"
        return textField
    }()

    override func viewDidLoad() {
        super.viewDidLoad()

        self.title = "Web View"
        view.backgroundColor = .systemBackground
        webView.navigationDelegate = self
        addressBar.delegate = self

        setupViews()
        loadWebsite()
    }

    private func setupViews() {
        addressBar.translatesAutoresizingMaskIntoConstraints = false
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(addressBar)
        view.addSubview(webView)

        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            addressBar.topAnchor.constraint(equalTo: guide.topAnchor, constant: 8),
            addressBar.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 8),
            addressBar.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -8),
            addressBar.heightAnchor.constraint(equalToConstant: 36),

            webView.topAnchor.constraint(equalTo: addressBar.bottomAnchor, constant: 8),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    func loadWebsite() {
        let text = (addressBar.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let urlString = text.isEmpty ? WebViewController.defaultURLString
            : (text.contains("://") ? text : "https://\(text)")
        guard let url = URL(string: urlString) else { return }
        webView.load(URLRequest(url: url))
    }
}

extension WebViewController: UITextFieldDelegate {
    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        loadWebsite()
        return true
    }
}

extension WebViewController: WKNavigationDelegate {
    
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        
    }
    
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
   
    }
    
    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(.performDefaultHandling, nil)
    }
        
    func webView(_ webView: WKWebView, authenticationChallenge challenge: URLAuthenticationChallenge, shouldAllowDeprecatedTLS decisionHandler: @escaping (Bool) -> Void) {
        decisionHandler(true)
    }
    
    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.navigationType == .linkActivated {
            guard let url = navigationAction.request.url else {return}
            webView.load(URLRequest(url: url))
        }
        decisionHandler(.allow)
    }
    
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, preferences: WKWebpagePreferences) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        if navigationAction.navigationType == .linkActivated {
            guard let url = navigationAction.request.url else {return(.cancel, preferences)}
            webView.load(URLRequest(url: url))
        }
        return (.allow, preferences)
    }
}

#endif
