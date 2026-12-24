import AppKit
import SwiftUI
import UniformTypeIdentifiers

// 「AI 整理」页（A.1 改版）：左栏主题筛选 + 紧凑列表（默认）/ 缩略图网格 + 右边详情。
// 和访达一样选择：框选 / 竖拖连选、⇧ 连选、⌘ 加减、⌘A、空格快速查看、右键菜单。
// 键盘审阅：↩ 确认、⌫ 忽略、1–9 归到左栏第 N 个主题，做完选中自动移到下一个。
//
// 安全：确认 / 改主题 / 忽略 / 不再建议都只改拾掇自己的索引，不动文件。唯一会动文件的是右键「移到废纸篓」
// （AIOrganizeTrash：先复查指纹、只进废纸篓、⌘Z 放回）。拖动只在拾掇里面认（拖到左栏主题上改主题），
// 拖到访达 / 别的 App 没有任何效果。只在云端的文件不生成缩略图、不进快速查看，不会被下载。

// MARK: - 拖动（只在拾掇自己里面认）

enum AIReviewDrag {
    static let typeIdentifier = "com.shiduo.ai-organize.record"
    static let type = UTType(exportedAs: typeIdentifier, conformingTo: .data)

    /// 一个（或几个）建议的拖动内容：指纹，一行一个。只给本进程看（访达、别的 App 拿不到，也就不会拷贝 / 移动文件）。
    static func provider(_ fingerprints: [String]) -> NSItemProvider {
        let provider = NSItemProvider()
        let data = Data(fingerprints.joined(separator: "\n").utf8)
        provider.registerDataRepresentation(forTypeIdentifier: typeIdentifier, visibility: .ownProcess) { completion in
            completion(data, nil)
            return nil
        }
        return provider
    }

    /// 读出拖进来的指纹（读完回到主线程调用 done）。
    static func load(_ providers: [NSItemProvider], done: @escaping @MainActor ([String]) -> Void) -> Bool {
        let matching = providers.filter { $0.hasItemConformingToTypeIdentifier(typeIdentifier) }
        guard !matching.isEmpty else { return false }
        let group = DispatchGroup()
        let lock = NSLock()
        var fingerprints: [String] = []
        for provider in matching {
            group.enter()
            _ = provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, _ in
                if let data, let text = String(data: data, encoding: .utf8) {
                    let list = text.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
                    lock.lock(); fingerprints += list; lock.unlock()
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            MainActor.assumeIsolated { done(fingerprints) }
        }
        return true
    }
}

// MARK: - 缩略图

/// 文件的缩略图：图片、截图、PDF 用快速查看缩略图（和主窗口共用 ThumbnailService 的缓存），其他用系统图标。
/// 只在云端的占位、离线硬盘上的文件只用按扩展名的图标，不读文件，不会触发下载。
struct AIRecordThumbnail: View {
    let record: AIIndexRecord
    let side: CGFloat
    var offline = false
    @State private var image: NSImage?

    var body: some View {
        Image(nsImage: image ?? AIRecordIcons.icon(forName: record.name))
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: side, height: side)
            .task(id: "\(record.fingerprint)#\(Int(side))#\(offline)") { await load() }
    }

    private func load() async {
        image = nil
        guard !record.isCloudPlaceholder, !offline else { return }
        let url = URL(fileURLWithPath: record.path)
        let edge = side * 1.5
        if let cached = ThumbnailService.shared.cached(for: url, size: edge) {
            image = cached
            return
        }
        // 生成前再查一次：现在还是不是只在云端（索引可能是旧的）。查不到文件也不生成。
        let path = record.path
        let local = await Task.detached(priority: .utility) { () -> Bool in
            guard FileManager.default.fileExists(atPath: path) else { return false }
            return !AIFolderScanner.isDataless(path: path)
        }.value
        guard local, !Task.isCancelled else { return }
        image = await ThumbnailService.shared.thumbnail(for: url, size: edge)
    }
}

/// 按扩展名的系统图标（缓存：几百行时不每行都去问系统）。
@MainActor
enum AIRecordIcons {
    private static var cache: [String: NSImage] = [:]

    static func icon(forName name: String) -> NSImage {
        let ext = (name as NSString).pathExtension.lowercased()
        if let cached = cache[ext] { return cached }
        let type = UTType(filenameExtension: ext) ?? .data
        let image = NSWorkspace.shared.icon(for: type)
        cache[ext] = image
        return image
    }
}

// MARK: - 页面

/// 「AI 整理」页。
struct AIOrganizeView: View {
    @ObservedObject private var ai = AIOrganizeStore.shared
    @EnvironmentObject private var ocr: OCRStore

    @State private var sheet: Sheet?
    @State private var filter: AIReviewFilter = .all
    @State private var rows: [AIReviewRow] = []
    @State private var selection: Set<String> = []
    @State private var anchor: String?
    @State private var previewURL: URL?
    @State private var pendingTrash: [AIIndexRecord] = []
    @State private var scrollTarget: String?
    @State private var pageWidth: CGFloat = 1100
    @State private var gridViewport: CGSize = .zero
    @FocusState private var gridFocused: Bool

    @AppStorage("aiOrganize.viewMode") private var viewMode = "list"
    @AppStorage("aiOrganize.sort") private var sortRaw = AIReviewSort.default.raw
    @AppStorage("aiOrganize.inspector") private var showInspector = true

    enum Sheet: Identifiable {
        case topics
        case settings
        var id: Self { self }
    }

    /// 网格格子的最小宽度和间距（↑ ↓ 每行几个按这个算）。
    private static let gridMinimum: CGFloat = 124
    private static let gridSpacing: CGFloat = 12

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 10)
            notices
            Divider()
            if ai.settings.enabled {
                reviewArea
            } else {
                ScrollView {
                    intro
                        .padding(24)
                }
            }
        }
        .background(GeometryReader { proxy in
            Color.clear
                .onAppear { pageWidth = proxy.size.width }
                .onChange(of: proxy.size.width) { pageWidth = proxy.size.width }
        })
        .navigationTitle("AI 整理")
        .onAppear {
            ai.pageAppeared(ocrTexts: ocr.texts)
            recompute()
        }
        .onDisappear { ai.pageDisappeared() }
        .onChange(of: ai.records) { recompute() }
        .onChange(of: ai.topics) {
            filter = AIReviewLogic.validFilter(filter, topics: ai.topics)
            recompute()
        }
        .onChange(of: ai.settings.watchedFolders) { recompute() }
        .onChange(of: filter) {
            selection = []
            anchor = nil
            recompute()
        }
        .onChange(of: sortRaw) { recompute() }
        .onChange(of: selection) { followSelection() }
        .nativeQuickLook($previewURL, in: previewURLs, forwardsArrowKeys: true)
        // 「文件」菜单的「移到废纸篓 ⌘⌫」：作用在这一页选中的文件（同样先复查、只进废纸篓、可以撤销）。
        .trashContext(ids: selection, items: { selectedRecords.map(Self.fileItem) }) { items in
            let paths = Set(items.map(\.path))
            requestTrash(selectedRecords.filter { paths.contains($0.path) })
        }
        .sheet(item: $sheet) { which in
            switch which {
            case .topics: AITopicsSheet()
            case .settings: AIOrganizeSettingsSheet()
            }
        }
        .alert(trashTitle, isPresented: Binding(get: { !pendingTrash.isEmpty }, set: { if !$0 { pendingTrash = [] } })) {
            Button("移到废纸篓", role: .destructive) {
                let list = pendingTrash
                pendingTrash = []
                performTrash(list)
            }
            Button("取消", role: .cancel) { pendingTrash = [] }
        } message: {
            Text("移之前会逐个核对文件没有改过（改过的会跳过）。可以马上按 ⌘Z 放回，30 天内也能在「清理记录」里恢复。")
        }
    }

    // MARK: 顶部

    private var header: some View {
        AdaptiveRow(spacing: 10) {
            HStack(spacing: 8) {
                Text("AI 整理")
                    .font(.title2.weight(.bold))
                    .lineLimit(1)
                    .fixedSize()
                ProBadge()
            }
            Text(subtitle)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
            if ai.settings.enabled {
                if !showsSidebar { filterMenu }
                scanButton
                viewModePicker
                if showsInspectorRoom {
                    Button {
                        showInspector.toggle()
                    } label: {
                        Image(systemName: "sidebar.right")
                            .symbolVariant(showInspector ? .fill : .none)
                    }
                    .buttonStyle(.borderless)
                    .help(showInspector ? String(localized: "隐藏详情") : String(localized: "显示详情"))
                }
            }
            Button {
                sheet = .topics
            } label: {
                Label("主题", systemImage: "tag")
            }
            Button {
                sheet = .settings
            } label: {
                Label("设置", systemImage: "gearshape")
            }
        }
        .controlSize(.regular)
    }

    private var scanButton: some View {
        Button {
            ai.rescan()
        } label: {
            if ai.isScanning {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("正在扫描…")
                }
            } else {
                Label("重新扫描", systemImage: "arrow.clockwise")
            }
        }
        .disabled(ai.isScanning)
    }

    private var viewModePicker: some View {
        Picker("显示方式", selection: $viewMode) {
            Image(systemName: "list.bullet")
                .accessibilityLabel(Text("列表"))
                .tag("list")
            Image(systemName: "square.grid.2x2")
                .accessibilityLabel(Text("缩略图"))
                .tag("grid")
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .help("列表 / 缩略图")
    }

    /// 窄窗口没有左栏时，筛选放进顶部的下拉菜单。
    private var filterMenu: some View {
        let counts = AIReviewLogic.counts(ai.visibleRecords, topics: ai.topics)
        return Menu {
            Picker("筛选", selection: $filter) {
                Text("全部建议 \(counts.all)").tag(AIReviewFilter.all)
                Text("待确认 \(counts.uncertain)").tag(AIReviewFilter.uncertain)
                Divider()
                ForEach(ai.topics) { topic in
                    Text("\(topic.name) \(counts.count(.topic(topic.id)))").tag(AIReviewFilter.topic(topic.id))
                }
                Divider()
                Text("已处理 \(counts.handled)").tag(AIReviewFilter.handled)
            }
            .pickerStyle(.inline)
        } label: {
            Label(filterTitle, systemImage: "line.3.horizontal.decrease.circle")
        }
        .fixedSize()
    }

    private var filterTitle: String {
        switch filter {
        case .all: return String(localized: "全部建议")
        case .uncertain: return String(localized: "待确认")
        case .handled: return String(localized: "已处理")
        case .topic(let id): return ai.topic(id)?.name ?? String(localized: "全部建议")
        }
    }

    private var subtitle: String {
        if !ai.settings.enabled { return String(localized: "按你定的主题给散文件出整理建议，只建议、不移动") }
        if ai.isScanning { return String(localized: "正在只读扫描监视的文件夹…") }
        let count = ai.visibleRecords.filter(AIReviewLogic.isOpen).count
        var text = String(localized: "\(count) 条建议等你确认")
        if let done = ai.lastReport?.finishedAt {
            text += String(localized: " · 上次扫描 \(done.formatted(date: .omitted, time: .shortened))")
        }
        return text
    }

    @ViewBuilder
    private var notices: some View {
        if let text = ai.readOnlyNotice {
            noticeRow(text, symbol: "lock")
        }
        if ai.indexUnavailable {
            noticeRow(String(localized: "建议索引打不开（可能是磁盘空间或权限问题），这次不扫描。"), symbol: "exclamationmark.triangle")
        }
    }

    private func noticeRow(_ text: String, symbol: String) -> some View {
        Label(text, systemImage: symbol)
            .font(.callout)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassCard(tint: .orange, radius: 10)
            .padding(.horizontal, 20)
            .padding(.bottom, 8)
    }

    // MARK: 没开启时

    private var intro: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                TintedIcon(symbol: "sparkles.rectangle.stack", tint: .mint, size: 44)
                Text("开启后，拾掇会：")
                    .font(.headline)
            }
            VStack(alignment: .leading, spacing: 6) {
                Label("只看监视文件夹（默认「下载」「桌面」）第一层的散文件，不进子文件夹", systemImage: "folder")
                Label("在本机读取文件名、下载来源和开头一小段文字，按你的主题给出建议和判断依据", systemImage: "text.magnifyingglass")
                Label("跳过系统目录、代码项目、隐藏文件和私密文件夹；只在云端的文件不会被下载", systemImage: "lock.shield")
                Label("确认只是标记，不会移动、改名或删除任何文件", systemImage: "hand.raised")
            }
            .font(.callout)
            Button {
                ai.setEnabled(true)
            } label: {
                Label("开启 AI 整理", systemImage: "sparkles")
                    .frame(minWidth: 140)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard()
    }

    // MARK: 开启后：左栏 + 列表 / 网格 + 详情

    /// 窗口够宽才显示左栏 / 详情（AdaptiveLayout 的思路：放不下就收起来，不把页面撑宽）。
    private var showsSidebar: Bool { pageWidth >= 700 }
    private var showsInspectorRoom: Bool { pageWidth >= 940 }
    private var showsInspector: Bool { showInspector && showsInspectorRoom }

    private var reviewArea: some View {
        HStack(spacing: 0) {
            if showsSidebar {
                AIReviewSidebar(filter: $filter, onDrop: dropOnTopic)
                    .frame(width: 210)
                Divider()
            }
            VStack(spacing: 0) {
                if !selection.isEmpty {
                    actionBar
                    Divider()
                }
                content
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if showsInspector {
                Divider()
                AIReviewInspector(rows: selectedRows, offline: { ai.isOffline($0) },
                                  actions: inspectorActions)
                    .frame(width: 290)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if rows.isEmpty {
            emptyState
        } else if viewMode == "grid" {
            grid
        } else {
            list
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: filter == .handled ? "checkmark.circle" : "tray")
                .font(.system(size: 34))
                .foregroundStyle(.tertiary)
            Text(emptyText)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyText: String {
        if ai.isScanning { return String(localized: "正在扫描，建议会陆续出现在这里。") }
        switch filter {
        case .handled: return String(localized: "还没有处理过的建议。")
        case .all: return String(localized: "现在没有要整理的建议。新文件进来后点「重新扫描」看看。")
        case .uncertain, .topic: return String(localized: "这里没有要处理的建议。")
        }
    }

    // MARK: 批量操作条

    private var actionBar: some View {
        let records = selectedRecords
        let anyOpen = records.contains(where: AIReviewLogic.isOpen)
        let anyDecided = records.contains { $0.status.isDecided }
        return AdaptiveRow(spacing: 8) {
            Text("已选 \(records.count) 个")
                .font(.callout.weight(.medium))
                .monospacedDigit()
            if anyOpen {
                Button {
                    confirmSelected()
                } label: {
                    Label("确认", systemImage: "checkmark.circle")
                }
                .help("把选中的文件标到建议的主题（↩，不移动文件）")
                .disabled(!records.contains { $0.topicID != nil })
            }
            topicMenu(records: records) {
                Label("改主题", systemImage: "tag")
            }
            .help("选一个主题（也可以按 1–9）")
            if anyOpen {
                Button {
                    ignoreSelected()
                } label: {
                    Label("忽略", systemImage: "eye.slash")
                }
                .help("不处理这些建议（⌫）")
                Button {
                    neverSelected()
                } label: {
                    Label("以后不再建议", systemImage: "hand.raised")
                }
                .help("以后扫描不再给这些文件出建议")
            }
            if anyDecided {
                Button {
                    undoSelected()
                } label: {
                    Label("撤回", systemImage: "arrow.uturn.backward")
                }
                .help("回到建议列表")
            }
            Spacer(minLength: 0)
            Text("↩ 确认 · ⌫ 忽略 · 1–9 改主题 · 空格 快速查看")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private func topicMenu<L: View>(records: [AIIndexRecord], @ViewBuilder label: () -> L) -> some View {
        Menu {
            ForEach(Array(ai.topics.enumerated()), id: \.element.id) { index, topic in
                Button {
                    changeTopic(records, to: topic)
                } label: {
                    Label(index < 9 ? "\(index + 1)  \(topic.name)" : topic.name, systemImage: topic.symbol)
                }
            }
        } label: {
            label()
        }
        .fixedSize()
    }

    // MARK: 列表

    private var sortBinding: Binding<[KeyPathComparator<AIReviewRow>]> {
        Binding(
            get: { [Self.comparator(for: AIReviewSort(raw: sortRaw))] },
            set: { newValue in
                guard let first = newValue.first, let key = Self.sortKey(for: first) else { return }
                sortRaw = AIReviewSort(key: key, ascending: first.order == .forward).raw
            }
        )
    }

    private static func comparator(for sort: AIReviewSort) -> KeyPathComparator<AIReviewRow> {
        let order: SortOrder = sort.ascending ? .forward : .reverse
        switch sort.key {
        case .name: return KeyPathComparator(\AIReviewRow.name, order: order)
        case .topic: return KeyPathComparator(\AIReviewRow.topicOrder, order: order)
        case .confidence: return KeyPathComparator(\AIReviewRow.confidence, order: order)
        case .folder: return KeyPathComparator(\AIReviewRow.folderName, order: order)
        case .modified: return KeyPathComparator(\AIReviewRow.modifiedSort, order: order)
        }
    }

    private static func sortKey(for comparator: KeyPathComparator<AIReviewRow>) -> AIReviewSortKey? {
        let path = comparator.keyPath
        if path == \AIReviewRow.name as PartialKeyPath<AIReviewRow> { return .name }
        if path == \AIReviewRow.topicOrder as PartialKeyPath<AIReviewRow> { return .topic }
        if path == \AIReviewRow.confidence as PartialKeyPath<AIReviewRow> { return .confidence }
        if path == \AIReviewRow.folderName as PartialKeyPath<AIReviewRow> { return .folder }
        if path == \AIReviewRow.modifiedSort as PartialKeyPath<AIReviewRow> { return .modified }
        return nil
    }

    private var list: some View {
        ScrollViewReader { proxy in
            Table(of: AIReviewRow.self, selection: $selection, sortOrder: sortBinding) {
                TableColumn("名称", value: \AIReviewRow.name) { row in
                    nameCell(row)
                }
                .width(min: 180, ideal: 340)
                TableColumn("主题", value: \AIReviewRow.topicOrder) { row in
                    topicCell(row)
                }
                .width(min: 80, ideal: 120)
                TableColumn("置信度", value: \AIReviewRow.confidence) { row in
                    cell(row) {
                        Text(row.record.topicID == nil ? "--" : Self.percent(row.confidence))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .width(min: 50, ideal: 64)
                TableColumn("位置", value: \AIReviewRow.folderName) { row in
                    cell(row) {
                        Text(row.folderName)
                            .foregroundStyle(.secondary)
                    }
                }
                .width(min: 50, ideal: 70)
                TableColumn("修改日期", value: \AIReviewRow.modifiedSort) { row in
                    cell(row) {
                        Text(row.modified.map(Self.dateText) ?? "--")
                            .foregroundStyle(.secondary)
                    }
                }
                .width(min: 100, ideal: 140)
            } rows: {
                ForEach(rows) { row in
                    TableRow(row)
                        .itemProvider { AIReviewDrag.provider([row.id]) }
                }
            }
            .scrollContentBackground(.hidden)
            // 右键菜单：macOS 15 起挂在每个单元格上（stableContextMenu，菜单开着时不会被重画改掉）；
            // 这里只留双击 / 回车的主操作，macOS 14 照旧由它弹菜单。
            .contextMenu(forSelectionType: String.self) { ids in
                if #available(macOS 15.0, *) {
                    EmptyView()
                } else if !ids.isEmpty {
                    recordMenu(records(ids))
                }
            } primaryAction: { ids in
                // 回车：确认（和键盘审阅一致）；双击：打开文件。
                if let event = NSApp.currentEvent, event.type == .keyDown, event.keyCode == 36 || event.keyCode == 76 {
                    selection = ids
                    confirmSelected()
                    return
                }
                open(records(ids))
            }
            // 竖着拖动连选多行；横着拖才是拖动（拖到左栏主题上改主题）。
            .tableDragSelect()
            .modifier(AIReviewKeys(onSpace: toggleQuickLook, onReturn: confirmSelected, onDelete: ignoreSelected,
                                   onDigit: setTopicDigit, onEscape: closeQuickLook))
            .onChange(of: scrollTarget) {
                guard let id = scrollTarget else { return }
                proxy.scrollTo(id)
                scrollTarget = nil
            }
        }
    }

    /// 列表单元格：撑满列宽（点在空白处也算这一行），挂上右键菜单快照和悬停说明（判断依据）。
    private func cell<C: View>(_ row: AIReviewRow, @ViewBuilder content: () -> C) -> some View {
        content()
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .help(tooltip(row))
            .stableContextMenu { recordMenu(targets(for: row)) }
    }

    private func nameCell(_ row: AIReviewRow) -> some View {
        cell(row) {
            HStack(spacing: 6) {
                AIRecordThumbnail(record: row.record, side: 18, offline: ai.isOffline(row.record))
                    .quickLookSource(URL(fileURLWithPath: row.path))
                Text(row.name)
                    .truncationMode(.middle)
                if row.record.isCloudPlaceholder {
                    Image(systemName: "icloud")
                        .foregroundStyle(.secondary)
                        .help("只在云端：只看了文件名，没有下载")
                }
                if ai.isOffline(row.record) {
                    Text("离线")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    private func topicCell(_ row: AIReviewRow) -> some View {
        cell(row) {
            HStack(spacing: 4) {
                if let topic = ai.topic(row.record.topicID) {
                    AITopicChip(topic: topic)
                } else {
                    Text("待确认")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let status = Self.statusText(row.record.status) {
                    Text(status)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: 缩略图网格

    private var gridColumns: Int {
        let width = max(0, gridViewport.width - 32)
        return max(1, Int((width + Self.gridSpacing) / (Self.gridMinimum + Self.gridSpacing)))
    }

    private var grid: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: Self.gridMinimum), spacing: Self.gridSpacing)],
                          spacing: 14) {
                    ForEach(rows) { row in
                        MarqueeSelected(row.id, committed: selection.contains(row.id)) { selected in
                            gridCell(row, selected: selected)
                        }
                        .marqueeItem(row.id)
                        .id(row.id)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, minHeight: gridViewport.height, alignment: .top)
                // 在空白处拖动：框选（⇧ 加选、⌘ 反选、Esc 取消、拖到边缘自动滚动）；点一下空白处取消选中。
                .marqueeSelection(ids: { rows.map(\.id) }, selection: $selection, hitInset: 6,
                                  layoutKey: AnyHashable([AnyHashable(gridViewport.width), AnyHashable(rows.count)]),
                                  onBegin: { gridFocused = true },
                                  onEnd: { anchor = MarqueeSelectionLogic.firstSelected(rows.map(\.id), in: selection) })
            }
            .background(GeometryReader { geometry in
                Color.clear
                    .onAppear { gridViewport = geometry.size }
                    .onChange(of: geometry.size) { gridViewport = geometry.size }
            })
            .focusable()
            .focused($gridFocused)
            .focusEffectDisabled()
            .selectionKeyCommands(selectAll: selectAll, clear: {
                if previewURL != nil { previewURL = nil; return true }
                guard !selection.isEmpty else { return false }
                selection = []
                return true
            })
            .modifier(AIReviewKeys(onSpace: toggleQuickLook, onReturn: confirmSelected, onDelete: ignoreSelected,
                                   onDigit: setTopicDigit, onEscape: nil))
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
                guard press.modifiers.subtracting([.numericPad, .function]).isEmpty else { return .ignored }
                switch press.key {
                case .leftArrow: step(-1)
                case .rightArrow: step(1)
                case .upArrow: step(-gridColumns)
                default: step(gridColumns)
                }
                return .handled
            }
            .onChange(of: scrollTarget) {
                guard let id = scrollTarget else { return }
                proxy.scrollTo(id)
                scrollTarget = nil
            }
        }
    }

    private func gridCell(_ row: AIReviewRow, selected: Bool) -> some View {
        AIGridCell(row: row, topic: ai.topic(row.record.topicID), selected: selected, offline: ai.isOffline(row.record))
            .contentShape(Rectangle())
            .onTapGesture { click(row) }
            .simultaneousGesture(TapGesture(count: 2).onEnded { open([row.record]) })
            .onDrag { AIReviewDrag.provider(targets(for: row).map(\.fingerprint)) }
            .help(tooltip(row))
            .stableContextMenu { recordMenu(targets(for: row)) }
    }

    private func click(_ row: AIReviewRow) {
        gridFocused = true
        let flags = NSEvent.modifierFlags
        let result = MarqueeSelectionLogic.click(row.id, in: rows.map(\.id), selection: selection, anchor: anchor,
                                                 shift: flags.contains(.shift), command: flags.contains(.command),
                                                 style: .finder)
        selection = result.selection
        anchor = result.anchor
    }

    private func step(_ offset: Int) {
        let ids = rows.map(\.id)
        guard !ids.isEmpty else { return }
        let index = ids.firstIndex { selection.contains($0) } ?? (offset > 0 ? -1 : ids.count)
        let target = min(max(index + offset, 0), ids.count - 1)
        selection = [ids[target]]
        anchor = ids[target]
        scrollTarget = ids[target]
    }

    private func selectAll() {
        selection = Set(rows.map(\.id))
        anchor = rows.first?.id
    }

    // MARK: 右键菜单（右键那一刻取的快照，弹出后不再变）

    private func recordMenu(_ records: [AIIndexRecord]) -> some View {
        let topics = ai.topics
        let offline = records.contains { ai.isOffline($0) }
        let anyOpen = records.contains(where: AIReviewLogic.isOpen)
        let anyDecided = records.contains { $0.status.isDecided }
        let single = records.count == 1 ? records.first : nil
        let ext = single.map { ($0.name as NSString).pathExtension.lowercased() } ?? ""
        return Group {
            if anyOpen {
                Button(records.count > 1 ? String(localized: "确认 \(records.count) 个") : String(localized: "确认")) {
                    act(records) { ai.confirm(records) }
                }
                .disabled(!records.contains { $0.topicID != nil })
            }
            Menu("改主题") {
                ForEach(Array(topics.enumerated()), id: \.element.id) { index, topic in
                    Button {
                        changeTopic(records, to: topic)
                    } label: {
                        Label(index < 9 ? "\(index + 1)  \(topic.name)" : topic.name, systemImage: topic.symbol)
                    }
                }
            }
            if anyOpen {
                Button("忽略") { act(records) { ai.ignore(records) } }
                Menu("以后不再建议") {
                    Button(records.count > 1 ? String(localized: "这 \(records.count) 个文件") : String(localized: "这个文件")) {
                        act(records) { ai.neverSuggest(records) }
                    }
                    if let single, !ext.isEmpty {
                        Button("所有 .\(ext) 文件") { act(records) { ai.neverSuggestExtension(single) } }
                    }
                }
            }
            if anyDecided {
                Button("撤回") { act(records) { records.forEach { ai.undoDecision($0) } } }
            }
            Divider()
            Button("快速查看") { quickLook(records) }
                .disabled(offline || records.allSatisfy(\.isCloudPlaceholder))
            Button("打开") { open(records) }
                .disabled(offline)
            Button("在访达中显示") {
                NSWorkspace.shared.activateFileViewerSelecting(records.map { URL(fileURLWithPath: $0.path) })
            }
            .disabled(offline)
            Button("拷贝路径") { FileActions.copy(records.map(\.path).joined(separator: "\n")) }
            Divider()
            Button(records.count > 1 ? String(localized: "移到废纸篓（\(records.count) 个）…") : String(localized: "移到废纸篓")) {
                requestTrash(records)
            }
            .disabled(offline)
        }
    }

    // MARK: 动作（只改索引，做完选中移到下一个）

    /// 做一个动作：做完后重新排一遍，选中移到下一个（AIReviewLogic.selectionAfterAction）。
    private func act(_ records: [AIIndexRecord], _ action: () -> Void) {
        guard !records.isEmpty else { return }
        let acted = Set(records.map(\.fingerprint))
        let old = rows.map(\.id)
        action()
        recompute()
        moveSelection(acted: acted, oldOrder: old, newOrder: rows.map(\.id))
    }

    private func moveSelection(acted: Set<String>, oldOrder: [String], newOrder: [String]) {
        let next = AIReviewLogic.selectionAfterAction(acted: acted, oldOrder: oldOrder, newOrder: newOrder)
        selection = next.map { [$0] } ?? []
        anchor = next
        scrollTarget = next
    }

    private func confirmSelected() {
        let records = selectedRecords
        guard !records.isEmpty else { return }
        guard records.contains(where: { $0.topicID != nil }) else {
            LibraryStore.shared?.showToast(String(localized: "还没有主题：按 1–9 选一个，或者右键「改主题」"))
            return
        }
        act(records) { ai.confirm(records) }
    }

    private func ignoreSelected() {
        let records = selectedRecords.filter(AIReviewLogic.isOpen)
        act(records) { ai.ignore(records) }
    }

    private func neverSelected() {
        let records = selectedRecords.filter(AIReviewLogic.isOpen)
        act(records) { ai.neverSuggest(records) }
    }

    private func undoSelected() {
        let records = selectedRecords.filter { $0.status.isDecided }
        act(records) { records.forEach { ai.undoDecision($0) } }
    }

    private func changeTopic(_ records: [AIIndexRecord], to topic: AITopic) {
        act(records) { ai.changeTopic(records, to: topic) }
    }

    private func setTopicDigit(_ digit: Int) {
        guard let topic = AIReviewLogic.topic(forDigit: digit, topics: ai.topics) else {
            LibraryStore.shared?.showToast(String(localized: "没有第 \(digit) 个主题"))
            return
        }
        changeTopic(selectedRecords, to: topic)
    }

    /// 拖到左栏主题上：只改索引里的主题。
    private func dropOnTopic(_ topic: AITopic, _ providers: [NSItemProvider]) -> Bool {
        AIReviewDrag.load(providers) { fingerprints in
            let set = Set(fingerprints)
            let records = ai.visibleRecords.filter { set.contains($0.fingerprint) }
            guard !records.isEmpty else { return }
            changeTopic(records, to: topic)
        }
    }

    private func open(_ records: [AIIndexRecord]) {
        for record in records where !ai.isOffline(record) {
            NSWorkspace.shared.open(URL(fileURLWithPath: record.path))
        }
    }

    // MARK: 移到废纸篓（唯一动文件的操作）

    private var trashTitle: String {
        String(localized: "把 \(pendingTrash.count) 个文件移到废纸篓？")
    }

    /// 超过 1 个先确认；1 个直接移（可以 ⌘Z）。
    private func requestTrash(_ records: [AIIndexRecord]) {
        let list = records.filter { !ai.isOffline($0) }
        guard !list.isEmpty else { return }
        if list.count > 1 {
            pendingTrash = list
        } else {
            performTrash(list)
        }
    }

    private func performTrash(_ records: [AIIndexRecord]) {
        let acted = Set(records.map(\.fingerprint))
        let old = rows.map(\.id)
        AIOrganizeTrash.trash(records)
        // 移到废纸篓在后台做：先把选中挪到下一个（记录稍后从列表里消失）。
        moveSelection(acted: acted, oldOrder: old, newOrder: old.filter { !acted.contains($0) })
    }

    // MARK: 快速查看（只在云端 / 离线的不预览，不会触发下载）

    private func canPreview(_ record: AIIndexRecord) -> Bool {
        !record.isCloudPlaceholder && !ai.isOffline(record)
    }

    private var previewURLs: [URL] {
        rows.filter { canPreview($0.record) }.map { URL(fileURLWithPath: $0.path) }
    }

    private func toggleQuickLook() {
        if previewURL != nil {
            previewURL = nil
            return
        }
        quickLook(selectedRecords)
    }

    private func quickLook(_ records: [AIIndexRecord]) {
        guard let record = records.first(where: canPreview) else {
            if !records.isEmpty {
                LibraryStore.shared?.showToast(String(localized: "只在云端或硬盘没连上的文件不预览（不会下载）"))
            }
            return
        }
        previewURL = URL(fileURLWithPath: record.path)
    }

    private func closeQuickLook() -> Bool {
        guard previewURL != nil else { return false }
        previewURL = nil
        return true
    }

    private func followSelection() {
        guard previewURL != nil, let record = selectedRecords.first(where: canPreview) else { return }
        let url = URL(fileURLWithPath: record.path)
        if previewURL != url { previewURL = url }
    }

    // MARK: 数据

    private func recompute() {
        let topics = ai.topics
        let current = AIReviewLogic.validFilter(filter, topics: topics)
        let records = AIReviewLogic.records(ai.visibleRecords, filter: current, topics: topics)
        var names: [String: String] = [:]
        let built = records.map { record -> AIReviewRow in
            let name = names[record.folder] ?? FileManager.default.displayName(atPath: record.folder)
            names[record.folder] = name
            return AIReviewRow(record: record, topics: topics, folderName: name)
        }
        let next = AIReviewLogic.sorted(built, by: AIReviewSort(raw: sortRaw))
        if next != rows { rows = next }
        // 不在列表里了的选中去掉（被别的标签处理掉、扫描后文件没了……）。
        let ids = Set(next.map(\.id))
        let kept = selection.intersection(ids)
        if kept != selection { selection = kept }
    }

    private var selectedRows: [AIReviewRow] {
        rows.filter { selection.contains($0.id) }
    }

    private var selectedRecords: [AIIndexRecord] {
        selectedRows.map(\.record)
    }

    private func records(_ ids: Set<String>) -> [AIIndexRecord] {
        rows.filter { ids.contains($0.id) }.map(\.record)
    }

    /// 右键的那一项在选中里 → 作用在全部选中；不在 → 只作用在这一项（和访达一样）。
    private func targets(for row: AIReviewRow) -> [AIIndexRecord] {
        selection.contains(row.id) ? selectedRecords : [row.record]
    }

    private func tooltip(_ row: AIReviewRow) -> String {
        var lines = [row.name]
        if !row.record.reason.isEmpty { lines.append(String(localized: "判断依据：\(row.record.reason)")) }
        lines.append((row.path as NSString).abbreviatingWithTildeInPath)
        return lines.joined(separator: "\n")
    }

    private var inspectorActions: AIReviewInspector.Actions {
        AIReviewInspector.Actions(
            confirm: confirmSelected,
            ignore: ignoreSelected,
            undo: undoSelected,
            changeTopic: { changeTopic(selectedRecords, to: $0) },
            quickLook: { quickLook(selectedRecords) },
            reveal: { NSWorkspace.shared.activateFileViewerSelecting(selectedRecords.map { URL(fileURLWithPath: $0.path) }) })
    }

    // MARK: 文字

    static func percent(_ value: Double) -> String {
        "\(Int((value * 100).rounded()))%"
    }

    static func dateText(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    static func statusText(_ status: AIFileStatus) -> String? {
        switch status {
        case .confirmed: return String(localized: "已确认")
        case .ignored: return String(localized: "已忽略")
        case .never: return String(localized: "不再建议")
        case .pending, .uncertain: return nil
        }
    }

    /// 给「文件」菜单的 ⌘⌫ 用的文件快照（只用到路径和名字）。
    static func fileItem(_ record: AIIndexRecord) -> FileItem {
        FileItem(path: record.path, name: record.name, size: AIFingerprint.parts(record.fingerprint)?.size ?? 0,
                 contentType: nil, typeTree: [], modified: AIFingerprint.parts(record.fingerprint)?.modified,
                 created: nil, lastUsed: nil, added: nil, whereFroms: [], isScreenshot: false, bundleID: nil,
                 isDirectory: false)
    }
}

// MARK: - 键盘审阅

/// 列表和网格共用的按键：空格快速查看、↩ 确认、⌫ 忽略（⌘⌫ 交给「文件」菜单移到废纸篓）、1–9 改主题、Esc 关预览。
private struct AIReviewKeys: ViewModifier {
    let onSpace: () -> Void
    let onReturn: () -> Void
    let onDelete: () -> Void
    let onDigit: (Int) -> Void
    let onEscape: (() -> Bool)?

    private static func plain(_ press: KeyPress) -> Bool {
        press.modifiers.subtracting([.numericPad, .function, .capsLock]).isEmpty
    }

    func body(content: Content) -> some View {
        content
            .onKeyPress(.space) {
                onSpace()
                return .handled
            }
            .onKeyPress(.return) {
                guard NSEvent.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return .ignored }
                onReturn()
                return .handled
            }
            .onKeyPress(keys: [.delete, .deleteForward]) { press in
                guard Self.plain(press) else { return .ignored }
                onDelete()
                return .handled
            }
            .onKeyPress(characters: .decimalDigits) { press in
                guard Self.plain(press), let digit = AIReviewLogic.digit(from: press.characters) else { return .ignored }
                onDigit(digit)
                return .handled
            }
            .onKeyPress(.escape) {
                guard let onEscape, onEscape() else { return .ignored }
                return .handled
            }
    }
}

// MARK: - 左栏

struct AIReviewSidebar: View {
    @ObservedObject private var ai = AIOrganizeStore.shared
    @Binding var filter: AIReviewFilter
    let onDrop: (AITopic, [NSItemProvider]) -> Bool
    @State private var targeted: UUID?

    var body: some View {
        let counts = AIReviewLogic.counts(ai.visibleRecords, topics: ai.topics)
        VStack(spacing: 0) {
            List(selection: Binding<AIReviewFilter?>(get: { filter }, set: { if let value = $0 { filter = value } })) {
                Section("建议") {
                    row(String(localized: "全部建议"), symbol: "tray.full", tint: .accentColor, count: counts.all)
                        .tag(Self.tag(.all))
                    row(String(localized: "待确认"), symbol: "questionmark.circle", tint: .gray, count: counts.uncertain)
                        .tag(Self.tag(.uncertain))
                        .help("依据不多、或者两个主题都像：选一个主题，或者忽略")
                }
                Section("主题") {
                    ForEach(Array(ai.topics.enumerated()), id: \.element.id) { index, topic in
                        topicRow(topic, index: index, count: counts.count(.topic(topic.id)))
                            .tag(Self.tag(.topic(topic.id)))
                    }
                }
                Section {
                    row(String(localized: "已处理"), symbol: "checkmark.circle", tint: .green, count: counts.handled)
                        .tag(Self.tag(.handled))
                        .help("确认、忽略、不再建议过的（可以撤回）")
                }
                Section("监视的文件夹") {
                    ForEach(ai.settings.watchedFolders, id: \.self) { folder in
                        folderRow(folder)
                            .selectionDisabled()
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            Label("只建议、不移动", systemImage: "checkmark.shield")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .help("「确认」「改主题」只是在拾掇里把文件标到主题，不会移动、改名或删除任何文件；只有右键「移到废纸篓」会动文件（先核对、可撤销）。文字只在本机读取（每个文件最多 2500 字），存下来的摘要和依据会隐藏身份证号、手机号、银行卡号。")
        }
    }

    /// List 的选中是 AIReviewFilter?：标签也用可选值，两边类型一致。
    private static func tag(_ filter: AIReviewFilter) -> AIReviewFilter? { filter }

    private func row(_ title: String, symbol: String, tint: Color, count: Int) -> some View {
        HStack(spacing: 6) {
            Label {
                Text(title)
                    .lineLimit(1)
            } icon: {
                Image(systemName: symbol)
                    .foregroundStyle(tint)
            }
            Spacer(minLength: 4)
            Text("\(count)")
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private func topicRow(_ topic: AITopic, index: Int, count: Int) -> some View {
        let tint = AITopicPalette.color(topic.colorIndex)
        return HStack(spacing: 6) {
            Label {
                Text(topic.name)
                    .lineLimit(1)
            } icon: {
                Image(systemName: topic.symbol)
                    .foregroundStyle(tint)
            }
            Spacer(minLength: 4)
            if index < 9 {
                Text("\(index + 1)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 4)
                    .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.secondary.opacity(0.35)))
            }
            Text("\(count)")
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.vertical, 1)
        .background(RoundedRectangle(cornerRadius: 5).fill(targeted == topic.id ? tint.opacity(0.25) : Color.clear))
        .onDrop(of: [AIReviewDrag.type], isTargeted: dropBinding(topic.id)) { providers in
            onDrop(topic, providers)
        }
        .help(index < 9 ? String(localized: "按 \(index + 1) 把选中的文件归到「\(topic.name)」；也可以把文件拖到这里")
                        : String(localized: "把文件拖到这里归到「\(topic.name)」"))
    }

    /// 拖动经过这个主题时高亮。
    private func dropBinding(_ id: UUID) -> Binding<Bool> {
        Binding(get: { targeted == id }, set: { isOver in
            if isOver {
                targeted = id
            } else if targeted == id {
                targeted = nil
            }
        })
    }

    private func folderRow(_ folder: String) -> some View {
        let scan = ai.folderScan(folder)
        var help = (folder as NSString).abbreviatingWithTildeInPath
        if let scan {
            let summary = AIOrganizeText.skipSummary(scan)
            if !summary.isEmpty { help += "\n" + summary }
            if !scan.notes.isEmpty { help += "\n" + scan.notes.prefix(5).joined(separator: "\n") }
        }
        return HStack(spacing: 6) {
            Label(FileManager.default.displayName(atPath: folder),
                  systemImage: scan?.status == .offline ? "externaldrive.badge.xmark" : "folder")
                .lineLimit(1)
            Spacer(minLength: 4)
            if let scan {
                Text(AIOrganizeText.status(scan))
                    .font(.caption)
                    .foregroundStyle(scan.status == .ok ? Color.secondary : Color.orange)
                    .lineLimit(1)
            }
        }
        .help(help)
    }
}

// MARK: - 缩略图格子

struct AIGridCell: View {
    let row: AIReviewRow
    let topic: AITopic?
    let selected: Bool
    let offline: Bool

    var body: some View {
        VStack(spacing: 6) {
            AIRecordThumbnail(record: row.record, side: 88, offline: offline)
                .quickLookSource(URL(fileURLWithPath: row.path))
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Color.primary.opacity(0.1) : Color.clear))
            Text(row.name)
                .font(.callout)
                .lineLimit(2)
                .truncationMode(.middle)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .foregroundStyle(selected ? Color.white : Color.primary)
                .background(RoundedRectangle(cornerRadius: 4).fill(selected ? Color.accentColor : Color.clear))
            HStack(spacing: 4) {
                if let topic {
                    AITopicChip(topic: topic)
                } else {
                    Text("待确认")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if row.record.isCloudPlaceholder {
                    Image(systemName: "icloud")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
    }
}

// MARK: - 右边详情

struct AIReviewInspector: View {
    struct Actions {
        let confirm: () -> Void
        let ignore: () -> Void
        let undo: () -> Void
        let changeTopic: (AITopic) -> Void
        let quickLook: () -> Void
        let reveal: () -> Void
    }

    @ObservedObject private var ai = AIOrganizeStore.shared
    let rows: [AIReviewRow]
    let offline: (AIIndexRecord) -> Bool
    let actions: Actions

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if rows.count == 1, let row = rows.first {
                    single(row)
                } else if rows.count > 1 {
                    multiple
                } else {
                    empty
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("选中一个文件，这里显示判断依据")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Label("↩  确认", systemImage: "return")
                Label("⌫  忽略", systemImage: "delete.left")
                Label("1–9  归到左栏第 N 个主题", systemImage: "number")
                Label("空格  快速查看", systemImage: "eye")
                Label("⇧ / ⌘ 点按、拖动框选：多选", systemImage: "cursorarrow.rays")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }

    private var multiple: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("已选 \(rows.count) 个文件")
                .font(.headline)
            Text("用上面的按钮或快捷键一起处理：↩ 确认、⌫ 忽略、1–9 改主题。")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func single(_ row: AIReviewRow) -> some View {
        let record = row.record
        let isOffline = offline(record)
        return VStack(alignment: .leading, spacing: 14) {
            AIRecordThumbnail(record: record, side: 150, offline: isOffline)
                .quickLookSource(URL(fileURLWithPath: record.path))
                .frame(maxWidth: .infinity)
                .onTapGesture(count: 2) { actions.quickLook() }
            Text(record.name)
                .font(.headline)
                .lineLimit(3)
                .textSelection(.enabled)
            HStack(spacing: 6) {
                if let topic = ai.topic(record.topicID) {
                    AITopicChip(topic: topic)
                } else {
                    Text("待确认")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if record.topicID != nil {
                    Text(AIOrganizeText.confidence(record.confidence))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let status = AIOrganizeView.statusText(record.status) {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            buttons(record)
            section(String(localized: "判断依据")) {
                Text(record.reason.isEmpty ? String(localized: "没有记下依据") : record.reason)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !record.keywords.isEmpty {
                section(String(localized: "关键词")) {
                    Text(record.keywords.joined(separator: String(localized: "、")))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !record.summary.isEmpty {
                section(String(localized: "开头的文字（已隐藏敏感信息）")) {
                    Text(record.summary)
                        .lineLimit(8)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            section(String(localized: "信息")) {
                VStack(alignment: .leading, spacing: 4) {
                    info(String(localized: "位置"), row.folderName)
                    info(String(localized: "修改日期"), row.modified.map(AIOrganizeView.dateText) ?? "--")
                    info(String(localized: "大小"), row.size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "--")
                    Text((record.path as NSString).abbreviatingWithTildeInPath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(record.path)
                }
            }
            if record.isCloudPlaceholder {
                Label("只在云端：只看了文件名，没有下载", systemImage: "icloud")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if isOffline {
                Label("硬盘没连上", systemImage: "externaldrive.badge.xmark")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    @ViewBuilder
    private func buttons(_ record: AIIndexRecord) -> some View {
        WrapLayout(spacing: 6, lineSpacing: 6) {
            if AIReviewLogic.isOpen(record) {
                Button("确认", action: actions.confirm)
                    .buttonStyle(.borderedProminent)
                    .disabled(record.topicID == nil)
            }
            Menu("改主题") {
                ForEach(Array(ai.topics.enumerated()), id: \.element.id) { index, topic in
                    Button {
                        actions.changeTopic(topic)
                    } label: {
                        Label(index < 9 ? "\(index + 1)  \(topic.name)" : topic.name, systemImage: topic.symbol)
                    }
                }
            }
            .fixedSize()
            if AIReviewLogic.isOpen(record) {
                Button("忽略", action: actions.ignore)
            } else {
                Button("撤回", action: actions.undo)
            }
            Button("在访达中显示", action: actions.reveal)
                .disabled(offline(record))
        }
        .controlSize(.small)
    }

    private func section<C: View>(_ title: String, @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
                .font(.callout)
        }
    }

    private func info(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 60, alignment: .leading)
            Text(value)
                .lineLimit(1)
        }
        .font(.caption)
    }
}
