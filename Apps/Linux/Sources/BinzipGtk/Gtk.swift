// SPDX-License-Identifier: MIT
// Binzip for Linux - small Swift helpers over the GTK 4 C API (casts, signals, GValues,
// main-loop dispatch, file choosers). GTK's variadic functions are avoided on purpose.

import CGtk
import Foundation

typealias Widget = UnsafeMutablePointer<GtkWidget>

@inline(__always) func cast<T>(_ p: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<T>! {
    p.map { UnsafeMutablePointer<T>(OpaquePointer($0)) }
}

@inline(__always) func cast<T, U>(_ p: UnsafeMutablePointer<U>?) -> UnsafeMutablePointer<T>! {
    p.map { UnsafeMutablePointer<T>(OpaquePointer($0)) }
}

// Many GTK 4 types are opaque structs and import as OpaquePointer.
@inline(__always) func cast<U>(_ p: UnsafeMutablePointer<U>?) -> OpaquePointer! { p.map { OpaquePointer($0) } }
@inline(__always) func cast(_ p: UnsafeMutableRawPointer?) -> OpaquePointer! { p.map { OpaquePointer($0) } }
@inline(__always) func cast<T>(_ p: OpaquePointer?) -> UnsafeMutablePointer<T>! { p.map { UnsafeMutablePointer<T>($0) } }

@inline(__always) func raw(_ p: OpaquePointer?) -> UnsafeMutableRawPointer? { p.map { UnsafeMutableRawPointer($0) } }
@inline(__always) func raw<T>(_ p: UnsafeMutablePointer<T>?) -> UnsafeMutableRawPointer? { p.map { UnsafeMutableRawPointer($0) } }

let gTRUE: gboolean = 1
let gFALSE: gboolean = 0
let gTypeString: GType = 16 << 2
let gTypeInt: GType = 6 << 2

// MARK: - closures as signal handlers

final class Box<T> {
    let value: T
    init(_ v: T) { value = v }
}

private let releaseBox: GClosureNotify = { data, _ in
    if let data { Unmanaged<AnyObject>.fromOpaque(data).release() }
}

private func retain(_ o: AnyObject) -> gpointer { Unmanaged.passRetained(o).toOpaque() }

private func connect(_ instance: UnsafeMutableRawPointer?, _ signal: String, _ handler: GCallback, _ box: AnyObject) {
    g_signal_connect_data(instance, signal, handler, retain(box), releaseBox, GConnectFlags(rawValue: 0))
}

/// Signals of the form `void (*)(Instance*, gpointer)` (clicked, activate, changed, destroy...).
func onSignal(_ instance: UnsafeMutableRawPointer?, _ signal: String, _ f: @escaping () -> Void) {
    let cb: @convention(c) (gpointer?, gpointer?) -> Void = { _, data in
        Unmanaged<Box<() -> Void>>.fromOpaque(data!).takeUnretainedValue().value()
    }
    connect(instance, signal, unsafeBitCast(cb, to: GCallback.self), Box(f))
}

func onClicked<T>(_ w: UnsafeMutablePointer<T>, _ f: @escaping () -> Void) { onSignal(raw(w), "clicked", f) }

/// GtkTreeView "row-activated": (view, path, column, data)
func onRowActivated(_ view: Widget, _ f: @escaping (Int) -> Void) {
    let cb: @convention(c) (gpointer?, OpaquePointer?, gpointer?, gpointer?) -> Void = { _, path, _, data in
        guard let path, let idx = gtk_tree_path_get_indices(path) else { return }
        Unmanaged<Box<(Int) -> Void>>.fromOpaque(data!).takeUnretainedValue().value(Int(idx[0]))
    }
    connect(raw(view), "row-activated", unsafeBitCast(cb, to: GCallback.self), Box(f))
}

/// GtkNativeDialog "response": (dialog, response_id, data)
func onResponse(_ dialog: UnsafeMutableRawPointer?, _ f: @escaping (Int32) -> Void) {
    let cb: @convention(c) (gpointer?, gint, gpointer?) -> Void = { _, response, data in
        Unmanaged<Box<(Int32) -> Void>>.fromOpaque(data!).takeUnretainedValue().value(response)
    }
    connect(dialog, "response", unsafeBitCast(cb, to: GCallback.self), Box(f))
}

/// GtkDropTarget "drop": (target, const GValue*, x, y, data) -> gboolean
func onFileDrop(_ widget: Widget, _ f: @escaping ([URL]) -> Void) {
    let target = gtk_drop_target_new(gdk_file_list_get_type(), GDK_ACTION_COPY)
    let cb: @convention(c) (gpointer?, UnsafePointer<GValue>?, Double, Double, gpointer?) -> gboolean = { _, value, _, _, data in
        guard let value, let boxed = g_value_get_boxed(value) else { return gFALSE }
        var urls: [URL] = []
        var node = gdk_file_list_get_files(OpaquePointer(boxed))
        while let n = node {
            if let file = n.pointee.data, let path = g_file_get_path(OpaquePointer(file)) {
                urls.append(URL(fileURLWithPath: String(cString: path)))
                g_free(path)
            }
            node = n.pointee.next
        }
        Unmanaged<Box<([URL]) -> Void>>.fromOpaque(data!).takeUnretainedValue().value(urls)
        return gTRUE
    }
    connect(raw(target), "drop", unsafeBitCast(cb, to: GCallback.self), Box(f))
    gtk_widget_add_controller(widget, target)
}

// MARK: - main loop

/// Runs `f` on the GTK main loop (safe to call from any thread).
func onMain(_ f: @escaping () -> Void) {
    let cb: @convention(c) (gpointer?) -> gboolean = { data in
        let box = Unmanaged<Box<() -> Void>>.fromOpaque(data!).takeRetainedValue()
        box.value()
        return gFALSE // G_SOURCE_REMOVE
    }
    g_idle_add(cb, Unmanaged.passRetained(Box(f)).toOpaque())
}

// MARK: - widgets

func label(_ text: String, xalign: Float = 0) -> Widget {
    let l = gtk_label_new(text)!
    gtk_label_set_xalign(cast(l), xalign)
    return l
}

func setLabel(_ l: Widget, _ text: String) { gtk_label_set_text(cast(l), text) }

func box(_ vertical: Bool, spacing: Int32 = 6, _ children: [Widget] = []) -> Widget {
    let b = gtk_box_new(vertical ? GTK_ORIENTATION_VERTICAL : GTK_ORIENTATION_HORIZONTAL, spacing)!
    for c in children { gtk_box_append(cast(b), c) }
    return b
}

func append(_ b: Widget, _ child: Widget) { gtk_box_append(cast(b), child) }

func margins(_ w: Widget, _ m: Int32) {
    gtk_widget_set_margin_top(w, m); gtk_widget_set_margin_bottom(w, m)
    gtk_widget_set_margin_start(w, m); gtk_widget_set_margin_end(w, m)
}

func button(_ title: String, _ f: @escaping () -> Void) -> Widget {
    let b = gtk_button_new_with_label(title)!
    onClicked(b, f)
    return b
}

/// Large toolbar button: the colored icon above a label.
func toolButton(_ title: String, icon: String, fallback: String, dropdown: Bool = false, _ f: @escaping () -> Void) -> Widget {
    let b = gtk_button_new()!
    gtk_widget_add_css_class(b, "flat")
    let img = Icons.image(icon, size: 26, fallback: fallback)
    let text = label(dropdown ? title + " ▾" : title, xalign: 0.5)
    gtk_widget_add_css_class(text, "caption")
    gtk_button_set_child(cast(b), box(true, spacing: 2, [img, text]))
    gtk_widget_set_tooltip_text(b, title)
    onClicked(b, f)
    return b
}

func scrolled(_ child: Widget) -> Widget {
    let s = gtk_scrolled_window_new()!
    gtk_scrolled_window_set_child(cast(s), child)
    gtk_widget_set_vexpand(s, gTRUE)
    gtk_widget_set_hexpand(s, gTRUE)
    return s
}

func entryText(_ w: Widget) -> String {
    guard let p = gtk_editable_get_text(cast(w)) else { return "" }
    return String(cString: p)
}

func setEntryText(_ w: Widget, _ s: String) { gtk_editable_set_text(cast(w), s) }

func dropDown(_ items: [String], selected: Int) -> Widget {
    var cStrings: [UnsafeMutablePointer<CChar>?] = items.map { strdup($0) }
    cStrings.append(nil)
    let dd = cStrings.withUnsafeBufferPointer { buf in
        gtk_drop_down_new_from_strings(UnsafeRawPointer(buf.baseAddress!).assumingMemoryBound(to: UnsafePointer<CChar>?.self))!
    }
    for p in cStrings { free(p) }
    gtk_drop_down_set_selected(cast(dd), guint(max(0, selected)))
    return dd
}

func dropDownSelected(_ w: Widget) -> Int { Int(gtk_drop_down_get_selected(cast(w))) }

func checkButton(_ title: String, active: Bool) -> Widget {
    let c = gtk_check_button_new_with_label(title)!
    gtk_check_button_set_active(cast(c), active ? gTRUE : gFALSE)
    return c
}

func isChecked(_ w: Widget) -> Bool { gtk_check_button_get_active(cast(w)) != 0 }

// MARK: - tree / list stores

func setValue(_ store: UnsafeMutablePointer<GtkListStore>, _ iter: inout GtkTreeIter, _ column: Int32, _ text: String) {
    var v = GValue()
    g_value_init(&v, gTypeString)
    g_value_set_string(&v, text)
    gtk_list_store_set_value(store, &iter, column, &v)
    g_value_unset(&v)
}

func setValue(_ store: UnsafeMutablePointer<GtkTreeStore>, _ iter: inout GtkTreeIter, _ column: Int32, _ text: String) {
    var v = GValue()
    g_value_init(&v, gTypeString)
    g_value_set_string(&v, text)
    gtk_tree_store_set_value(store, &iter, column, &v)
    g_value_unset(&v)
}

func stringValue(_ model: OpaquePointer?, _ iter: inout GtkTreeIter, _ column: Int32) -> String {
    var v = GValue()
    gtk_tree_model_get_value(model, &iter, column, &v)
    defer { g_value_unset(&v) }
    guard let p = g_value_get_string(&v) else { return "" }
    return String(cString: p)
}

/// Adds a text column (optionally with an icon) bound to model columns.
func addColumn(_ view: Widget, title: String, textColumn: Int32, iconColumn: Int32? = nil, expand: Bool = false,
               alignRight: Bool = false, onHeaderClick: (() -> Void)? = nil) {
    let col = gtk_tree_view_column_new()!
    gtk_tree_view_column_set_title(col, title)
    gtk_tree_view_column_set_resizable(col, gTRUE)
    gtk_tree_view_column_set_expand(col, expand ? gTRUE : gFALSE)
    if let ic = iconColumn {
        let r = gtk_cell_renderer_pixbuf_new()!
        gtk_tree_view_column_pack_start(col, r, gFALSE)
        gtk_tree_view_column_add_attribute(col, r, "icon-name", ic)
    }
    let r = gtk_cell_renderer_text_new()!
    if alignRight { gtk_cell_renderer_set_alignment(r, 1.0, 0.5) }
    gtk_tree_view_column_pack_start(col, r, gTRUE)
    gtk_tree_view_column_add_attribute(col, r, "text", textColumn)
    if let click = onHeaderClick {
        gtk_tree_view_column_set_clickable(col, gTRUE)
        onSignal(raw(col), "clicked", click)
    }
    gtk_tree_view_append_column(cast(view), col)
}

/// Selected row indices of a list view.
func selectedRows(_ view: Widget) -> [Int] {
    let sel = gtk_tree_view_get_selection(cast(view))
    var out: [Int] = []
    var node = gtk_tree_selection_get_selected_rows(sel, nil)
    let head = node
    while let n = node {
        if let p = n.pointee.data {
            let path = OpaquePointer(p)
            if let idx = gtk_tree_path_get_indices(path) { out.append(Int(idx[0])) }
            gtk_tree_path_free(path)
        }
        node = n.pointee.next
    }
    g_list_free(head)
    return out
}

// MARK: - file choosers

/// Number of file choosers on screen (a quick action waits for its chooser before quitting).
enum FileChooserState {
    static var open = 0
}

/// Shows a native file chooser; calls back with the chosen URLs (empty on cancel).
func chooseFiles(parent: Widget?, title: String, folders: Bool, multiple: Bool, save: Bool = false,
                 suggestedName: String? = nil, _ done: @escaping ([URL]) -> Void) {
    let action = save ? GTK_FILE_CHOOSER_ACTION_SAVE : (folders ? GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER : GTK_FILE_CHOOSER_ACTION_OPEN)
    let parentWindow: UnsafeMutablePointer<GtkWindow>? = parent.map { cast($0) }
    guard let dialog = gtk_file_chooser_native_new(title, parentWindow, action, nil, nil) else { return }
    let chooser: OpaquePointer = dialog
    gtk_file_chooser_set_select_multiple(chooser, multiple ? gTRUE : gFALSE)
    if let n = suggestedName { gtk_file_chooser_set_current_name(chooser, n) }
    FileChooserState.open += 1
    onResponse(raw(dialog)) { response in
        FileChooserState.open -= 1
        var urls: [URL] = []
        if response == GTK_RESPONSE_ACCEPT.rawValue {
            let list = gtk_file_chooser_get_files(chooser)
            let n = g_list_model_get_n_items(list)
            for i in 0..<n {
                if let file = g_list_model_get_item(list, i) {
                    if let path = g_file_get_path(OpaquePointer(file)) {
                        urls.append(URL(fileURLWithPath: String(cString: path)))
                        g_free(path)
                    }
                    g_object_unref(file)
                }
            }
            g_object_unref(raw(list))
        }
        done(urls)
        g_object_unref(raw(dialog))
    }
    gtk_native_dialog_show(cast(dialog))
}

/// This program's file, resolved through /proc/self/exe (argv[0] is only "binzip-gtk" when the
/// app is started from the menu or PATH).
let executableURL: URL = {
    if let path = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe") {
        return URL(fileURLWithPath: path)
    }
    return URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
}()

func openWithDefaultApp(_ url: URL) {
    let uri = url.absoluteString
    g_app_info_launch_default_for_uri(uri, nil, nil)
}

// MARK: - properties, gestures, shortcuts, drag source

let gTypeBoolean: GType = 5 << 2

/// Sets a boolean GObject property (avoids the variadic g_object_set).
func setBoolProperty(_ object: UnsafeMutableRawPointer?, _ name: String, _ value: Bool) {
    var v = GValue()
    g_value_init(&v, gTypeBoolean)
    g_value_set_boolean(&v, value ? gTRUE : gFALSE)
    g_object_set_property(cast(object), name, &v)
    g_value_unset(&v)
}

func boolProperty(_ object: UnsafeMutableRawPointer?, _ name: String) -> Bool {
    var v = GValue()
    g_value_init(&v, gTypeBoolean)
    g_object_get_property(cast(object), name, &v)
    defer { g_value_unset(&v) }
    return g_value_get_boolean(&v) != 0
}

/// Secondary (right) click on `widget`, with the pointer position in widget coordinates.
func onRightClick(_ widget: Widget, _ f: @escaping (Double, Double) -> Void) {
    let gesture = gtk_gesture_click_new()!
    gtk_gesture_single_set_button(gesture, 3)
    let cb: @convention(c) (gpointer?, gint, Double, Double, gpointer?) -> Void = { _, _, x, y, data in
        Unmanaged<Box<(Double, Double) -> Void>>.fromOpaque(data!).takeUnretainedValue().value(x, y)
    }
    connect(UnsafeMutableRawPointer(gesture), "pressed", unsafeBitCast(cb, to: GCallback.self), Box(f))
    gtk_widget_add_controller(widget, gesture)
}

/// Keyboard shortcuts such as "<Control>o" or "Delete". `global` ones work wherever the
/// focus is inside the window; local ones only while `widget` (or a child) has the focus.
func addShortcut(_ widget: Widget, _ trigger: String, global: Bool = true, _ f: @escaping () -> Void) {
    let controller = gtk_shortcut_controller_new()!
    gtk_shortcut_controller_set_scope(controller, global ? GTK_SHORTCUT_SCOPE_GLOBAL : GTK_SHORTCUT_SCOPE_LOCAL)
    let cb: @convention(c) (UnsafeMutablePointer<GtkWidget>?, OpaquePointer?, gpointer?) -> gboolean = { _, _, data in
        Unmanaged<Box<() -> Void>>.fromOpaque(data!).takeUnretainedValue().value()
        return gTRUE
    }
    let release: @convention(c) (gpointer?) -> Void = { data in
        if let data { Unmanaged<AnyObject>.fromOpaque(data).release() }
    }
    let action = gtk_callback_action_new(cb, Unmanaged.passRetained(Box(f) as AnyObject).toOpaque(), release)
    let shortcut = gtk_shortcut_new(gtk_shortcut_trigger_parse_string(trigger), action)
    gtk_shortcut_controller_add_shortcut(controller, shortcut)
    gtk_widget_add_controller(widget, controller)
}

/// Dragging out of `widget`: `files` runs when a drag starts and returns the files to hand
/// over (for example items extracted to a temporary folder); an empty list cancels the drag.
func onDragFiles(_ widget: Widget, _ files: @escaping () -> [URL]) {
    let source = gtk_drag_source_new()!
    gtk_drag_source_set_actions(source, GDK_ACTION_COPY)
    let cb: @convention(c) (gpointer?, Double, Double, gpointer?) -> gpointer? = { _, _, _, data in
        let urls = Unmanaged<Box<() -> [URL]>>.fromOpaque(data!).takeUnretainedValue().value()
        guard !urls.isEmpty else { return nil }
        var list: UnsafeMutablePointer<GSList>?
        for u in urls { list = g_slist_append(list, raw(g_file_new_for_path(u.path))) }
        let fileList = gdk_file_list_new_from_list(list)
        var v = GValue()
        g_value_init(&v, gdk_file_list_get_type())
        g_value_take_boxed(&v, raw(fileList))
        let provider = gdk_content_provider_new_for_value(&v)
        g_value_unset(&v)
        g_slist_free_full(list) { g_object_unref($0) }
        return provider.map { UnsafeMutableRawPointer($0) }
    }
    connect(UnsafeMutableRawPointer(source), "prepare", unsafeBitCast(cb, to: GCallback.self), Box(files))
    gtk_widget_add_controller(widget, source)
}

// MARK: - menus

struct MenuItem {
    let title: String
    var enabled = true
    let action: () -> Void
    init(_ title: String, enabled: Bool = true, _ action: @escaping () -> Void) {
        self.title = title
        self.enabled = enabled
        self.action = action
    }
    /// A thin line between groups of items.
    static let separator = MenuItem("-") {}
}

/// A popover list of flat buttons attached to `anchor`, optionally pointing at (x, y) in it.
func showMenu(on anchor: Widget, at point: (Double, Double)? = nil, _ items: [MenuItem]) {
    let pop = gtk_popover_new()!
    gtk_popover_set_has_arrow(cast(pop), point == nil ? gTRUE : gFALSE)
    let list = box(true, spacing: 0)
    for item in items {
        if item.title == "-" {
            let sep = gtk_separator_new(GTK_ORIENTATION_HORIZONTAL)!
            gtk_widget_set_margin_top(sep, 4); gtk_widget_set_margin_bottom(sep, 4)
            append(list, sep)
            continue
        }
        let b = gtk_button_new_with_label(item.title)!
        gtk_widget_add_css_class(b, "flat")
        if let l = gtk_button_get_child(cast(b)) { gtk_label_set_xalign(cast(l), 0) }
        gtk_widget_set_sensitive(b, item.enabled ? gTRUE : gFALSE)
        let action = item.action
        onClicked(b) {
            gtk_popover_popdown(cast(pop))
            action()
        }
        append(list, b)
    }
    gtk_popover_set_child(cast(pop), list)
    gtk_widget_set_parent(pop, anchor)
    if let (x, y) = point {
        var rect = GdkRectangle(x: Int32(x), y: Int32(y), width: 1, height: 1)
        gtk_popover_set_pointing_to(cast(pop), &rect)
        gtk_popover_set_position(cast(pop), GTK_POS_BOTTOM)
    }
    onSignal(raw(pop), "closed") { onMain { gtk_widget_unparent(pop) } }
    gtk_popover_popup(cast(pop))
}

// MARK: - layout

func grid(rowSpacing: Int32 = 8, columnSpacing: Int32 = 12) -> Widget {
    let g = gtk_grid_new()!
    gtk_grid_set_row_spacing(cast(g), guint(rowSpacing))
    gtk_grid_set_column_spacing(cast(g), guint(columnSpacing))
    return g
}

func attach(_ g: Widget, _ child: Widget, column: Int32, row: Int32, width: Int32 = 1) {
    gtk_grid_attach(cast(g), child, column, row, width, 1)
}

/// A dimmed caption-sized label for secondary text.
func dimLabel(_ text: String, wrap: Bool = false) -> Widget {
    let l = label(wrap ? keepWordsTogether(text) : text)
    gtk_widget_add_css_class(l, "dim-label")
    if wrap {
        gtk_label_set_wrap(cast(l), gTRUE)
        gtk_label_set_max_width_chars(cast(l), 60)
    }
    return l
}

/// "notify::<property>" signals: (instance, GParamSpec*, data).
func onNotify(_ instance: UnsafeMutableRawPointer?, _ property: String, _ f: @escaping () -> Void) {
    let cb: @convention(c) (gpointer?, gpointer?, gpointer?) -> Void = { _, _, data in
        Unmanaged<Box<() -> Void>>.fromOpaque(data!).takeUnretainedValue().value()
    }
    connect(instance, "notify::" + property, unsafeBitCast(cb, to: GCallback.self), Box(f))
}

func onToggled(_ check: Widget, _ f: @escaping (Bool) -> Void) {
    onSignal(raw(check), "toggled") { f(isChecked(check)) }
}

func onSelected(_ dropDown: Widget, _ f: @escaping (Int) -> Void) {
    onNotify(raw(dropDown), "selected") { f(dropDownSelected(dropDown)) }
}

/// A label + control row for forms: the label column has a fixed width.
func formRow(_ title: String, _ control: Widget, labelWidth: Int32 = 170) -> Widget {
    let l = label(title)
    gtk_label_set_wrap(cast(l), gTRUE)
    gtk_widget_set_size_request(l, labelWidth, -1)
    gtk_widget_set_hexpand(control, gTRUE)
    return box(false, spacing: 12, [l, control])
}

/// Hangul may break between any two syllables; joining the letters of each word keeps line
/// breaks at spaces, as Korean text is normally wrapped.
func keepWordsTogether(_ s: String) -> String {
    var out = ""
    var previous: Character?
    for c in s {
        if let p = previous, !p.isWhitespace, !c.isWhitespace { out.append("\u{2060}") }
        out.append(c)
        previous = c
    }
    return out
}
