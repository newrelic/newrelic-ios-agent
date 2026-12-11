//
//  NetworkRequestsViewController.swift
//  ExpensesTracker
//
//  The Network Requests screen: every scenario in NetworkScenario.all, grouped by category. Tap a row to
//  run one scenario, a section's Run button to run its category, or Run in the navigation bar to run
//  everything in sequence. Each row shows what the scenario expected and what it observed.
//
//  Reached from the side menu. There is no Android counterpart; the Android app's network coverage was
//  the four request-error options in its test menu, which NewRelicTestMenu still carries unchanged.
//
//  Scenarios run one at a time, even under Run All, so each request's duration is its own and the order
//  of events in a session matches the order on screen.
//
//  Launching with `-ETNetworkScenarios local` (or `all`, or a category slug such as `failure`) opens this
//  screen from Home and starts that run, so the scenarios can be driven without UI automation — useful
//  because UI tooling that intercepts network traffic in-process changes what the agent sees.
//
//  Accessibility identifiers, for LambdaTest:
//      network.run                   the Run menu (items "Run Local Scenarios", "Run All Scenarios")
//      network.summary               the progress line; reads "Finished: …" when a run completes
//      network.section.<slug>        a section's Run button
//      network.scenario.<id>         a scenario row
//

import UIKit
import NewRelic

final class NetworkRequestsViewController: InstrumentedViewController {

    override var viewName: ViewName { .networkRequests }

    private enum RowState {
        case idle
        case running
        case done(NetworkOutcome, matched: Bool)
    }

    private let categories = NetworkScenario.Category.allCases.filter { !NetworkScenario.scenarios(in: $0).isEmpty }
    private lazy var scenariosByCategory = Dictionary(uniqueKeysWithValues: categories.map {
        ($0, NetworkScenario.scenarios(in: $0))
    })
    private var states: [String: RowState] = [:]
    private var isRunning = false

    private let tableView = UITableView(frame: .zero, style: .insetGrouped)
    private let summaryLabel = UILabel()
    private var runItem: UIBarButtonItem?

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Network Requests"

        configureRunMenu()
        configureSummary()
        configureTable()
        updateSummary(text: "\(NetworkScenario.all.count) scenarios. Tap one to run it, or use Run.")
    }

    // MARK: - Layout

    private func configureRunMenu() {
        let local = UIAction(title: "Run Local Scenarios", image: UIImage(systemName: "house")) { [weak self] _ in
            guard let self else { return }
            self.run(NetworkScenario.all.filter { $0.category != .external }, label: "local")
        }
        let everything = UIAction(title: "Run All Scenarios", image: UIImage(systemName: "globe")) { [weak self] _ in
            self?.run(NetworkScenario.all, label: "all")
        }
        let item = UIBarButtonItem(title: "Run", image: nil, primaryAction: nil,
                                   menu: UIMenu(children: [local, everything]))
        item.accessibilityIdentifier = "network.run"
        navigationItem.rightBarButtonItem = item
        runItem = item
    }

    private func configureSummary() {
        summaryLabel.font = .systemFont(ofSize: 13, weight: .medium)
        summaryLabel.textColor = .secondaryLabel
        summaryLabel.numberOfLines = 0
        summaryLabel.accessibilityIdentifier = "network.summary"
        summaryLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(summaryLabel)
    }

    private func configureTable() {
        tableView.dataSource = self
        tableView.delegate = self
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "scenario")
        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.backgroundColor = Theme.background
        view.addSubview(tableView)

        NSLayoutConstraint.activate([
            summaryLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            summaryLabel.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            summaryLabel.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            tableView.topAnchor.constraint(equalTo: summaryLabel.bottomAnchor, constant: 4),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    private func updateSummary(text: String) {
        summaryLabel.text = text
    }

    // MARK: - Launch argument

    private static var launchRequestConsumed = false

    /// The run requested with `-ETNetworkScenarios <set>`, returned once per process.
    static func consumeLaunchRequest() -> (scenarios: [NetworkScenario], label: String)? {
        guard !launchRequestConsumed else { return nil }
        launchRequestConsumed = true

        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-ETNetworkScenarios"), index + 1 < arguments.count else {
            return nil
        }
        let label = arguments[index + 1]
        switch label {
        case "all":   return (NetworkScenario.all, label)
        case "local": return (NetworkScenario.all.filter { $0.category != .external }, label)
        default:
            guard let category = NetworkScenario.Category.allCases.first(where: { $0.slug == label }) else { return nil }
            return (NetworkScenario.scenarios(in: category), label)
        }
    }

    // MARK: - Running

    func run(_ scenarios: [NetworkScenario], label: String) {
        guard !isRunning, !scenarios.isEmpty else { return }
        isRunning = true
        runItem?.isEnabled = false
        for scenario in scenarios { states[scenario.id] = .idle }
        tableView.reloadData()

        NewRelic.recordBreadcrumb("network_scenarios_started", attributes: ["set": label, "count": scenarios.count])

        Task { @MainActor in
            let started = Date()
            var mismatched: [String] = []
            for (index, scenario) in scenarios.enumerated() {
                updateSummary(text: "Running \(index + 1)/\(scenarios.count): \(scenario.title)")
                let matched = await execute(scenario)
                if !matched {
                    mismatched.append(scenario.id)
                }
            }

            let matched = scenarios.count - mismatched.count
            let seconds = Int(Date().timeIntervalSince(started))
            var text = "Finished: \(matched)/\(scenarios.count) matched expectations in \(seconds)s"
            if !mismatched.isEmpty {
                text += "\nMismatched: " + mismatched.joined(separator: ", ")
            }
            updateSummary(text: text)

            NewRelic.recordCustomEvent("NetworkScenarioRun", attributes: [
                "set": label,
                "total": scenarios.count,
                "matched": matched,
                "mismatched": mismatched.count,
                "mismatched_ids": String(mismatched.joined(separator: ",").prefix(4000)),
                "duration_s": seconds,
                "screen": viewName.rawValue
            ])
            showToast("Network scenarios finished: \(matched)/\(scenarios.count) matched")

            isRunning = false
            runItem?.isEnabled = true
        }
    }

    /// Runs one scenario and updates its row. Returns whether the outcome met the expectation.
    @discardableResult
    private func execute(_ scenario: NetworkScenario) async -> Bool {
        states[scenario.id] = .running
        reloadRow(for: scenario)

        let outcome = await scenario.run(from: viewName.rawValue)
        let matched = scenario.expectation.isMet(by: outcome)
        states[scenario.id] = .done(outcome, matched: matched)
        reloadRow(for: scenario)
        return matched
    }

    private func runSingle(_ scenario: NetworkScenario) {
        guard !isRunning else { return }
        isRunning = true
        Task { @MainActor in
            updateSummary(text: "Running: \(scenario.title)")
            let matched = await execute(scenario)
            updateSummary(text: "Finished: \(scenario.id) \(matched ? "matched" : "did not match") its expectation")
            isRunning = false
        }
    }

    private func reloadRow(for scenario: NetworkScenario) {
        guard let section = categories.firstIndex(of: scenario.category),
              let row = scenariosByCategory[scenario.category]?.firstIndex(where: { $0.id == scenario.id }) else {
            return
        }
        tableView.reloadRows(at: [IndexPath(row: row, section: section)], with: .none)
    }

    private func scenario(at indexPath: IndexPath) -> NetworkScenario {
        scenariosByCategory[categories[indexPath.section]]![indexPath.row]
    }
}

// MARK: - Table

extension NetworkRequestsViewController: UITableViewDataSource, UITableViewDelegate {

    func numberOfSections(in tableView: UITableView) -> Int {
        categories.count
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        scenariosByCategory[categories[section]]?.count ?? 0
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let scenario = scenario(at: indexPath)
        let cell = tableView.dequeueReusableCell(withIdentifier: "scenario", for: indexPath)
        cell.accessibilityIdentifier = "network.scenario.\(scenario.id)"

        var content = UIListContentConfiguration.subtitleCell()
        content.text = scenario.title
        content.textProperties.font = .systemFont(ofSize: 15, weight: .medium)
        content.secondaryTextProperties.color = .secondaryLabel
        content.secondaryTextProperties.numberOfLines = 0

        switch states[scenario.id] ?? .idle {
        case .idle:
            content.secondaryText = "Expects \(scenario.expectation.label)"
            cell.accessoryView = nil
        case .running:
            content.secondaryText = "Running…"
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            cell.accessoryView = spinner
        case .done(let outcome, let matched):
            content.secondaryText = outcome.summary + (matched ? "" : " — expected \(scenario.expectation.label)")
            let symbol = UIImageView(image: UIImage(systemName: matched ? "checkmark.circle.fill" : "xmark.octagon.fill"))
            symbol.tintColor = matched ? .systemGreen : .systemRed
            cell.accessoryView = symbol
        }
        cell.contentConfiguration = content
        return cell
    }

    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        let category = categories[section]

        let title = UILabel()
        title.text = category.rawValue.uppercased()
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = .secondaryLabel

        var configuration = UIButton.Configuration.plain()
        configuration.title = "Run"
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 0)
        let button = UIButton(configuration: configuration)
        button.accessibilityIdentifier = "network.section.\(category.slug)"
        button.addAction(UIAction { [weak self] _ in
            self?.run(NetworkScenario.scenarios(in: category), label: category.slug)
        }, for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [title, button])
        stack.axis = .horizontal
        stack.alignment = .center
        stack.isLayoutMarginsRelativeArrangement = true
        stack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 8, leading: 20, bottom: 4, trailing: 20)
        return stack
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        runSingle(scenario(at: indexPath))
    }
}
