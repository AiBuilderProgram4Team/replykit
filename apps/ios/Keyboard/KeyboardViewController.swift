import UIKit

final class KeyboardViewController: UIInputViewController {
    private let keys = UIStackView()
    private let status = UILabel()
    private let preview = UILabel()
    private let store = SnapshotStore.appGroupStore()
    private var actionButtons: [UIButton] = []
    private var refreshTask: Task<Void, Never>?
    private var assistance = OfflineAssistance()
    private var usesNumbers = false

    private lazy var cancelSuggestion = button("Cancel") { [weak self] in
        self?.assistance.cancel()
        self?.refreshStatus()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        actionButtons = AssistanceAction.allCases.map { action in
            button(action.rawValue) { [weak self] in self?.request(action) }
        }
        let header = UIStackView(arrangedSubviews: [status, cancelSuggestion])
        header.spacing = 4
        let layout = UIStackView(arrangedSubviews: [header, keyRow(actionButtons), preview, keys])
        layout.axis = .vertical
        layout.spacing = 4
        layout.translatesAutoresizingMaskIntoConstraints = false
        status.font = .preferredFont(forTextStyle: .caption2)
        status.textAlignment = .center
        preview.font = .preferredFont(forTextStyle: .caption1)
        preview.textAlignment = .center
        preview.numberOfLines = 3
        preview.setContentCompressionResistancePriority(.required, for: .vertical)
        preview.isHidden = true
        cancelSuggestion.isHidden = true
        keys.axis = .vertical
        keys.spacing = 3
        keys.distribution = .fillEqually
        view.addSubview(layout)
        NSLayoutConstraint.activate([
            layout.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 4),
            layout.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -4),
            layout.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 4),
            layout.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -4),
            view.heightAnchor.constraint(greaterThanOrEqualToConstant: 260),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        makeKeys()
        refreshStatus()
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }
                guard let self else { return }
                refreshStatus()
            }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        refreshTask?.cancel()
        refreshTask = nil
        assistance = OfflineAssistance()
        refreshStatus()
        super.viewWillDisappear(animated)
    }

    override func textDidChange(_ textInput: (any UITextInput)?) {
        super.textDidChange(textInput)
        inputChanged()
    }

    override func selectionDidChange(_ textInput: (any UITextInput)?) {
        super.selectionDidChange(textInput)
        inputChanged()
    }

    private func makeKeys() {
        keys.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let rows = usesNumbers ? ["1234567890", "-/:;()$&@", ".,?!'"] : ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
        for row in rows {
            keys.addArrangedSubview(keyRow(row.map { character in
                button(String(character)) { [weak self] in
                    self?.textDocumentProxy.insertText(String(character))
                    self?.inputChanged()
                }
            }))
        }

        let mode = button(usesNumbers ? "ABC" : "123") { [weak self] in
            self?.usesNumbers.toggle()
            self?.makeKeys()
        }
        let space = button("Space") { [weak self] in
            self?.textDocumentProxy.insertText(" ")
            self?.inputChanged()
        }
        let delete = button("Delete") { [weak self] in
            self?.textDocumentProxy.deleteBackward()
            self?.inputChanged()
        }
        var controls = [mode, space, delete]
        if needsInputModeSwitchKey {
            let switchKeyboard = button("Globe", action: {})
            switchKeyboard.setTitle("🌐", for: .normal)
            switchKeyboard.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
            switchKeyboard.accessibilityLabel = "Switch keyboard"
            controls.insert(switchKeyboard, at: 0)
        }
        keys.addArrangedSubview(keyRow(controls))
    }

    private func request(_ action: AssistanceAction) {
        let snapshot = try? store?.read(at: Date())
        assistance.request(action, snapshot: snapshot, at: Date())
        refreshStatus()
    }

    private func inputChanged() {
        if case .result = assistance.state { assistance.cancel() }
        refreshStatus()
    }

    private func refreshStatus() {
        let snapshot = try? store?.read(at: Date())
        let now = Date()
        assistance.recheck(snapshot: snapshot, at: now)
        let available = OfflineAssistance.canRequest(snapshot: snapshot, at: now)
        actionButtons.forEach { $0.isEnabled = available }
        switch assistance.state {
        case let .result(suggestion):
            status.text = "Mock \(suggestion.action.rawValue) · Copy in app"
            preview.text = suggestion.text + "\nChoose \(suggestion.action.rawValue) in the app."
            preview.isHidden = false
            cancelSuggestion.isHidden = false
        case .idle, .contextChanged, .cancelled:
            preview.text = nil
            preview.isHidden = true
            cancelSuggestion.isHidden = true
            if !available {
                status.text = "Offline typing · Stage context in the app"
            } else if assistance.state == .cancelled {
                status.text = "Suggestion cancelled"
            } else if assistance.state == .contextChanged {
                status.text = "Context changed · Choose again"
            } else {
                status.text = "Offline suggestions · Mock"
            }
        }
    }

    private func button(_ title: String, action: @escaping () -> Void) -> UIButton {
        let button = UIButton(type: .system)
        button.configuration = .bordered()
        button.configuration?.contentInsets = .zero
        button.setTitle(title, for: .normal)
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        return button
    }

    private func keyRow(_ buttons: [UIButton]) -> UIStackView {
        let row = UIStackView(arrangedSubviews: buttons)
        row.spacing = 3
        row.distribution = .fillEqually
        return row
    }
}
