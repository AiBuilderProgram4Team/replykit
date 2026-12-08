import UIKit

final class KeyboardViewController: UIInputViewController {
    private let keys = UIStackView()
    private let status = UILabel()
    private var usesNumbers = false

    override func viewDidLoad() {
        super.viewDidLoad()
        let layout = UIStackView(arrangedSubviews: [status, keys])
        layout.axis = .vertical
        layout.spacing = 4
        layout.translatesAutoresizingMaskIntoConstraints = false
        status.font = .preferredFont(forTextStyle: .caption2)
        status.textAlignment = .center
        keys.axis = .vertical
        keys.spacing = 3
        keys.distribution = .fillEqually
        view.addSubview(layout)
        NSLayoutConstraint.activate([
            layout.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 4),
            layout.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -4),
            layout.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 4),
            layout.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -4),
            view.heightAnchor.constraint(greaterThanOrEqualToConstant: 200),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        makeKeys()
        refreshStatus()
    }

    override func textDidChange(_ textInput: (any UITextInput)?) {
        super.textDidChange(textInput)
        refreshStatus()
    }

    private func makeKeys() {
        keys.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let rows = usesNumbers ? ["1234567890", "-/:;()$&@", ".,?!'"] : ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
        for row in rows {
            keys.addArrangedSubview(keyRow(row.map { character in
                button(String(character)) { [weak self] in
                    self?.textDocumentProxy.insertText(String(character))
                    self?.refreshStatus()
                }
            }))
        }

        let mode = button(usesNumbers ? "ABC" : "123") { [weak self] in
            self?.usesNumbers.toggle()
            self?.makeKeys()
        }
        let space = button("Space") { [weak self] in
            self?.textDocumentProxy.insertText(" ")
            self?.refreshStatus()
        }
        let delete = button("Delete") { [weak self] in
            self?.textDocumentProxy.deleteBackward()
            self?.refreshStatus()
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

    private func refreshStatus() {
        let snapshot = try? SnapshotStore.appGroupStore()?.read(at: Date())
        status.text = snapshot == nil ? "Offline typing" : "Staged context · copy from the app"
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
