"""Tray icon and settings window."""

import shutil
import subprocess

from PySide6.QtCore import Qt
from PySide6.QtGui import QAction, QGuiApplication, QIcon
from PySide6.QtWidgets import (
    QCheckBox, QComboBox, QDialog, QDialogButtonBox, QFormLayout, QHBoxLayout, QHeaderView, QLabel,
    QListWidget, QMenu, QPlainTextEdit, QPushButton, QSpinBox, QSystemTrayIcon, QTableWidget,
    QTableWidgetItem, QTabWidget, QVBoxLayout, QWidget)

from . import hotkey, paths
from .audio import microphones
from .cleaner import SYSTEM_PROMPT

_ICONS = {"idle": "audio-input-microphone", "recording": "media-record", "processing": "view-refresh"}
_LABELS = {"recording": "Recording…", "processing": "Transcribing…"}


def _shorten(text: str, length: int = 60) -> str:
    text = " ".join(text.split())
    return text if len(text) <= length else text[:length - 1] + "…"


class Tray(QSystemTrayIcon):
    def __init__(self, app, quit_app):
        super().__init__(QIcon.fromTheme(_ICONS["idle"]))
        self._app = app
        self._window = None
        self._menu = QMenu()
        self._quit = quit_app
        self.setContextMenu(self._menu)
        self.activated.connect(self._clicked)
        app.changed.connect(self._refresh)
        app.problem.connect(self._warn)
        self._refresh()

    def _clicked(self, reason):
        if reason == QSystemTrayIcon.ActivationReason.Trigger:
            self.show_window()

    def _warn(self, message: str):
        # Not Qt's showMessage(): that waits for the notification service, so while
        # Plasma is restarting the whole app, hotkey included, would stand still.
        subprocess.Popen(["notify-send", "--app-name=PTT Dictation", "--icon=dialog-warning",
                          "--expire-time=8000", "--hint=string:desktop-entry:ptt-dictation",
                          "PTT Dictation", message], stdin=subprocess.DEVNULL,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def _refresh(self):
        app = self._app
        key = hotkey.CHOICES[app.settings["hotkey"]][0]
        status = _LABELS.get(app.phase, f"Hold {key} to dictate")
        if app.speech_status != "ready":
            status = f"Speech model: {app.speech_status}"
        self.setIcon(QIcon.fromTheme(_ICONS[app.phase]))
        self.setToolTip(f"PTT Dictation\n{status}")

        menu = self._menu
        menu.clear()
        menu.addAction(status).setEnabled(False)
        menu.addAction(f"Cleanup model: {app.cleanup_status}").setEnabled(False)
        menu.addSeparator()
        for dictation in app.history[:5]:
            action = QAction(_shorten(dictation.text).replace("&", "&&"), menu)
            action.setToolTip("Copy")
            action.triggered.connect(lambda _=False, d=dictation: app.clipboard.set_text(d.text))
            menu.addAction(action)
        if app.history:
            menu.addAction("(click one to copy it)").setEnabled(False)
            menu.addSeparator()
        menu.addAction(QIcon.fromTheme("configure"), "History and settings…", self.show_window)
        menu.addAction(QIcon.fromTheme("application-exit"), "Quit", self._quit)

    def show_window(self):
        if self._window is None:
            self._window = Window(self._app)
        self._window.refresh()
        self._window.show()
        self._window.raise_()
        self._window.activateWindow()


class Window(QWidget):
    def __init__(self, app):
        super().__init__()
        self._app = app
        self.setWindowTitle("PTT Dictation")
        self.setWindowIcon(QIcon.fromTheme(_ICONS["idle"]))
        self.resize(620, 460)
        tabs = QTabWidget()
        tabs.addTab(self._history_tab(), "History")
        tabs.addTab(self._general_tab(), "Settings")
        tabs.addTab(self._cleanup_tab(), "Cleanup")
        self._corrections = _Table(
            app.settings, "corrections", ["heard", "corrected"], ["When it hears", "Write"],
            "Fixes for words it keeps getting wrong. Saving a fix in History adds them here by itself.")
        tabs.addTab(self._corrections, "Corrections")
        tabs.addTab(_Table(
            app.settings, "voice_commands", ["phrase", "replacement", "press_return"],
            ["When you say", "Type this", "Press Enter"],
            "Say exactly the phrase, and the text on the right is typed instead."), "Voice commands")
        layout = QVBoxLayout(self)
        layout.addWidget(tabs)
        app.changed.connect(self._refresh_history)

    def refresh(self):
        self._refresh_history()
        self._corrections.reload()
        self._fill_microphones()

    # --- history ---

    def _history_tab(self):
        page = QWidget()
        layout = QVBoxLayout(page)
        note = QLabel("The last 20 dictations. They are forgotten when the app quits.")
        note.setWordWrap(True)
        self._list = QListWidget()
        self._list.setWordWrap(True)
        self._list.itemDoubleClicked.connect(lambda _item: self._fix())
        self._list.currentRowChanged.connect(lambda _row: self._enable_buttons())
        self._copy_button = QPushButton(QIcon.fromTheme("edit-copy"), "Copy")
        self._copy_button.clicked.connect(self._copy)
        self._fix_button = QPushButton(QIcon.fromTheme("document-edit"), "Fix a mistake…")
        self._fix_button.clicked.connect(self._fix)
        buttons = QHBoxLayout()
        buttons.addStretch()
        buttons.addWidget(self._copy_button)
        buttons.addWidget(self._fix_button)
        layout.addWidget(note)
        layout.addWidget(self._list)
        layout.addLayout(buttons)
        return page

    def _refresh_history(self):
        row = self._list.currentRow()
        shown = [f"{d.time:%H:%M}  {d.text}" for d in self._app.history]
        if shown != [self._list.item(i).text() for i in range(self._list.count())]:
            self._list.clear()
            self._list.addItems(shown)
            self._list.setCurrentRow(min(max(row, 0), len(shown) - 1))
        self._enable_buttons()

    def _enable_buttons(self):
        chosen = self._selected() is not None
        self._copy_button.setEnabled(chosen)
        self._fix_button.setEnabled(chosen)

    def _selected(self):
        row = self._list.currentRow()
        return self._app.history[row] if 0 <= row < len(self._app.history) else None

    def _copy(self):
        if dictation := self._selected():
            self._app.clipboard.set_text(dictation.text)

    def _fix(self):
        dictation = self._selected()
        if dictation is None:
            return
        dialog = QDialog(self)
        dialog.setWindowTitle("Fix a mistake")
        dialog.resize(480, 260)
        layout = QVBoxLayout(dialog)
        note = QLabel("Change it to what you said. Replaced words are remembered for next time.")
        note.setWordWrap(True)
        editor = QPlainTextEdit(dictation.text)
        buttons = QDialogButtonBox(QDialogButtonBox.StandardButton.Save | QDialogButtonBox.StandardButton.Cancel)
        buttons.accepted.connect(dialog.accept)
        buttons.rejected.connect(dialog.reject)
        for widget in (note, editor, buttons):
            layout.addWidget(widget)
        if dialog.exec() == QDialog.DialogCode.Accepted:
            self._app.save_fix(dictation, editor.toPlainText())
            self._corrections.reload()

    # --- settings ---

    def _general_tab(self):
        page = QWidget()
        form = QFormLayout(page)
        settings = self._app.settings

        key = QComboBox()
        for name, (label, _option) in hotkey.CHOICES.items():
            key.addItem(label, name)
        key.setCurrentIndex(max(0, key.findData(settings["hotkey"])))
        key.activated.connect(lambda _i: self._set_hotkey(key.currentData()))
        form.addRow("Hold to dictate:", key)
        form.addRow("", _note("This key then does nothing else. Add Shift while holding it to rewrite "
                              "the selected text: say what to change, for example “make this shorter”."))

        self._microphone = QComboBox()
        self._microphone.activated.connect(
            lambda _i: settings.__setitem__("microphone", self._microphone.currentData()))
        self._fill_microphones()
        form.addRow("Microphone:", self._microphone)

        sounds = QCheckBox("Play a sound at the start and when the text lands")
        sounds.setChecked(settings["sounds"])
        sounds.toggled.connect(lambda on: settings.__setitem__("sounds", on))
        form.addRow("Sounds:", sounds)

        login = QCheckBox("Start when I log in")
        login.setChecked(paths.AUTOSTART.exists())
        login.toggled.connect(_set_autostart)
        form.addRow("Startup:", login)
        return page

    def _set_hotkey(self, choice: str):
        self._app.settings["hotkey"] = choice
        hotkey.set_key(choice)
        self._app.changed.emit()

    def _fill_microphones(self):
        chosen = self._app.settings["microphone"]
        self._microphone.clear()
        self._microphone.addItem("System default", "")
        for name, description in microphones():
            self._microphone.addItem(description, name)
        if chosen and self._microphone.findData(chosen) < 0:
            self._microphone.addItem(f"{chosen} (not connected)", chosen)
        self._microphone.setCurrentIndex(max(0, self._microphone.findData(chosen)))

    def _cleanup_tab(self):
        page = QWidget()
        layout = QVBoxLayout(page)
        settings = self._app.settings
        enabled = QCheckBox("Tidy longer dictations: remove “um”, repeats and false starts")
        enabled.setChecked(settings["cleanup"])

        def toggle(on):
            settings["cleanup"] = on
            self._app.cleanup_setting_changed()
        enabled.toggled.connect(toggle)

        in_ram = QCheckBox("Keep the cleanup model in normal memory, not on the graphics card (about 10× slower)")
        in_ram.setChecked(settings["cleanup_in_ram"])

        def move(on):
            settings["cleanup_in_ram"] = on
            self._app.cleanup_place_changed()
        in_ram.toggled.connect(move)

        minutes = QSpinBox()
        minutes.setRange(0, 240)
        minutes.setSuffix(" minutes")
        minutes.setSpecialValueText("never")
        minutes.setValue(settings["memory_saver_minutes"])
        minutes.valueChanged.connect(lambda value: settings.__setitem__("memory_saver_minutes", value))
        rest = QFormLayout()
        rest.addRow("Unload the cleanup model when unused for:", minutes)

        prompt = QPlainTextEdit(settings["cleanup_prompt"] or SYSTEM_PROMPT)

        def save_prompt():
            text = prompt.toPlainText().strip()
            settings["cleanup_prompt"] = "" if text == SYSTEM_PROMPT else text
        prompt.textChanged.connect(save_prompt)
        reset = QPushButton("Back to the standard instructions")
        reset.clicked.connect(lambda: prompt.setPlainText(SYSTEM_PROMPT))

        layout.addWidget(enabled)
        layout.addWidget(in_ram)
        layout.addLayout(rest)
        layout.addWidget(QLabel("Instructions for the cleanup model:"))
        layout.addWidget(prompt)
        layout.addWidget(reset, alignment=Qt.AlignmentFlag.AlignRight)
        return page


def _note(text: str) -> QLabel:
    label = QLabel(text)
    label.setWordWrap(True)
    label.setEnabled(False)
    return label


def _set_autostart(on: bool):
    if on:
        paths.AUTOSTART.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(paths.LAUNCHER, paths.AUTOSTART)
    else:
        paths.AUTOSTART.unlink(missing_ok=True)


class _Table(QWidget):
    """An editable list of rules that saves itself."""

    def __init__(self, settings, key: str, fields: list[str], headers: list[str], note: str):
        super().__init__()
        self._settings, self._key, self._fields = settings, key, fields
        self._table = QTableWidget(0, len(fields))
        self._table.setHorizontalHeaderLabels(headers)
        self._table.verticalHeader().hide()
        header = self._table.horizontalHeader()
        for column, name in enumerate(fields):
            header.setSectionResizeMode(column, QHeaderView.ResizeMode.ResizeToContents
                                        if name == "press_return" else QHeaderView.ResizeMode.Stretch)
        add = QPushButton(QIcon.fromTheme("list-add"), "Add")
        remove = QPushButton(QIcon.fromTheme("list-remove"), "Remove")
        add.clicked.connect(self._add)
        remove.clicked.connect(self._remove)
        buttons = QHBoxLayout()
        buttons.addStretch()
        buttons.addWidget(add)
        buttons.addWidget(remove)
        layout = QVBoxLayout(self)
        layout.addWidget(_note(note))
        layout.addWidget(self._table)
        layout.addLayout(buttons)
        self.reload()
        self._table.itemChanged.connect(lambda _item: self._save())

    def reload(self):
        self._table.blockSignals(True)
        self._table.setRowCount(0)
        for rule in self._settings[self._key]:
            self._append(rule)
        self._table.blockSignals(False)

    def _append(self, rule: dict):
        row = self._table.rowCount()
        self._table.insertRow(row)
        for column, name in enumerate(self._fields):
            if name == "press_return":
                item = QTableWidgetItem()
                item.setFlags(Qt.ItemFlag.ItemIsEnabled | Qt.ItemFlag.ItemIsSelectable
                              | Qt.ItemFlag.ItemIsUserCheckable)
                item.setCheckState(Qt.CheckState.Checked if rule.get(name) else Qt.CheckState.Unchecked)
            else:
                item = QTableWidgetItem(rule.get(name, ""))
            self._table.setItem(row, column, item)

    def _add(self):
        self._table.blockSignals(True)
        self._append({})
        self._table.blockSignals(False)
        self._table.setCurrentCell(self._table.rowCount() - 1, 0)
        self._table.editItem(self._table.currentItem())

    def _remove(self):
        if self._table.currentRow() >= 0:
            self._table.removeRow(self._table.currentRow())
            self._save()

    def _save(self):
        rules = []
        for row in range(self._table.rowCount()):
            rule = {}
            for column, name in enumerate(self._fields):
                item = self._table.item(row, column)
                rule[name] = (item.checkState() == Qt.CheckState.Checked if name == "press_return"
                              else item.text().strip())
            # A half-filled row is still being typed; keep it out of the settings.
            if rule[self._fields[0]] and rule[self._fields[1]]:
                rules.append(rule)
        self._settings[self._key] = rules
