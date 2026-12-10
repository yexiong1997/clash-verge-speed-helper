#!/usr/bin/env python3
"""Render the real AppKit views with synthetic, in-memory data only."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import sys

PROJECT = Path(__file__).resolve().parent.parent
DRIVER = r'''
private enum FixtureMotion { static var reduced = false }
extension MultiAppDelegate {
    func verifyGraphite(_ output: URL) throws -> [[String: Any]] {
        var checks: [[String: Any]] = []
        func check(_ name: String, _ passed: Bool, _ detail: String = "") {
            checks.append(["check": name, "passed": passed, "detail": detail])
        }
        let option = ProfileOption(uid: "synthetic", name: "示例订阅", path: "/fixture/unused.yaml", isCurrent: true)
        let names = ["JP 日本东京 01 · 电信联通", "JP 日本东京 02 · 电信联通", "HK 香港 01 · 三网优化", "SG 新加坡 01 · 家宽优化", "US 美国洛杉矶 01 · 流媒体", "HK 香港 05 · 电信联通", "JP 日本大阪 02 · 联通优化", "SG 新加坡 03 · 高速线路", "DE 德国法兰克福 01", "US 美国圣何塞 03"]
        let profile = MultiProfileSnapshot(option: option, data: Data("synthetic".utf8), version: MultiFileVersion(stat()), names: names)
        let batch = MultiPreparedBatch(registry: [option], registryData: Data(), registryVersion: MultiFileVersion(stat()), profiles: [profile], options: MultiBatchOptions(downloadBytes: 1_048_576, streams: 2, latencyTimeout: "3s", downloadTimeout: "3s"), parallel: 10, jobCount: names.count, requestedBytes: names.count * 1_048_576, previewOnly: true)
        registry = [option]; selected = [option.id]; selectionPreview = batch
        rows = multiPreviewRows(batch); nodeSelection = Set(rows.map(\.identity))
        for i in 0..<5 {
            rows[i].measurement = VerifiedMeasurement(nodeName: names[i], nodeType: i % 2 == 0 ? "VLESS" : "Trojan", headAttempts: 6, headSuccesses: 6, latencyMilliseconds: Double(38 + i * 17), jitterMilliseconds: 4.2, expectedBytes: 1_048_576, receivedBytes: 1_048_576, downloadComplete: true, downloadBytesPerSecond: Double(20 - i * 2) * 1_048_576)
            rows[i].state = "有效"
        }
        rows[8].state = "无效"; rows[9].state = "无效"
        buildWindow(); window.appearance = NSAppearance(named: .darkAqua)
        reloadVisibleRows(); updateControls()
        status.stringValue = "合成数据验收 · 未连接订阅、未启动测速或切换"
        let rootView = window.contentView!
        func rect(_ view: NSView) -> NSRect { view.convert(view.bounds, to: rootView) }
        func save(_ name: String, _ size: NSSize, _ appearance: NSAppearance.Name) throws {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(size); rootView.layoutSubtreeIfNeeded()
            (rootView as? MultiClearAmbientCanvas)?.invalidateAppearance()
            rootView.displayIfNeeded()
            let bitmap = rootView.bitmapImageRepForCachingDisplay(in: rootView.bounds)!
            rootView.cacheDisplay(in: rootView.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent(name))
        }
        let groups: [[(String, NSView)]] = [
            [("liveMode", liveModeButton), ("historyMode", historyModeButton), ("advanced", advancedToggleButton), ("stop", stopButton), ("funnel", funnelButton)],
            [("group", groupPopup), ("refreshGroups", refreshGroupsButton), ("autoSwitch", autoSwitch), ("health", healthStatusPill)],
            [("eco", presetEcoButton), ("balanced", presetBalancedButton), ("accurate", presetAccurateButton), ("dedup", dedupToggleButton)],
            [("parallel", parallelBox), ("size", sizePopup), ("mode", modePopup), ("interval", intervalPopup), ("schedule", scheduleButton), ("export", copyButton), ("load", loadTestButton), ("start", startButton)],
            [("patrolQuota", patrolQuotaPopup), ("patrol", patrolButton), ("patrolInfo", patrolInfoButton), ("trayToggle", trayMinimizeButton)],
            [("hideTray", hideToTrayButton), ("switchResult", switchResultButton)],
            [("collapse", collapseTableButton), ("all", filterAllButton), ("valid", filterValidButton), ("testing", filterTestingButton), ("failed", filterFailedButton), ("search", nodeSearch), ("topN", topNBox), ("choose", selectTopNButton), ("checkAll", selectShownButton), ("clear", clearShownButton)]
        ]
        for width in [1240.0, 1080.0] {
            try save("native-dark-\(Int(width)).png", NSSize(width: width, height: width == 1080 ? 700 : 800), .darkAqua)
            check("window honors \(Int(width)) width", abs(rootView.bounds.width - width) < 1, "actual:\(rootView.bounds.size), fitting:\(rootView.fittingSize)")
            var errors: [String] = []
            for group in groups {
                let visible = group.filter { !$0.1.isHidden }
                for (name, view) in visible {
                    let frame = rect(view)
                    if !NSContainsRect(rootView.bounds, frame) || frame.width < 20 || frame.height < 14 { errors.append("\(name):\(frame)") }
                }
                for i in 1..<visible.count {
                    if rect(visible[i-1].1).maxX > rect(visible[i].1).minX + 1 { errors.append("overlap:\(visible[i-1].0)/\(visible[i].0)") }
                }
            }
            check("controls fit at \(Int(width))", errors.isEmpty, errors.joined(separator: ";"))
            check("ten original columns at \(Int(width))", resultTable.tableColumns.count == 10)
        }
        try save("native-light-1240.png", NSSize(width: 1240, height: 800), .aqua)
        // Render & verify the Option-2 Calm Home View (Top 5 Recommendation Cards + collapsed advanced drawer)
        advancedDrawerExpanded = false
        showFullNodeTable = false
        updateControls()
        for width in [1240.0, 1080.0] {
            try save("native-recommend-dark-\(Int(width)).png", NSSize(width: width, height: width == 1080 ? 700 : 800), .darkAqua)
            check("recommend home view fits at \(Int(width))",
                  !recommendDeckSurface.isHidden && (tableCardView?.isHidden == true) &&
                  advancedDrawerSurface.isHidden && recommendCardsStack.arrangedSubviews.count == 5 &&
                  abs(rootView.bounds.width - width) < 1,
                  "cards=\(recommendCardsStack.arrangedSubviews.count) bounds=\(rootView.bounds.size)")
        }
        try save("native-recommend-light-1240.png", NSSize(width: 1240, height: 800), .aqua)
        advancedDrawerExpanded = true
        showFullNodeTable = true
        updateControls()
        // Exercise Long-Term Leaderboard view layout & rendering at 1240 and 1080
        let nowSec = Date().timeIntervalSince1970
        for (idx, name) in names.prefix(5).enumerated() {
            for sampleIdx in 0..<3 {
                telemetryStore.recordSample(TelemetrySampleRecord(
                    timestamp: nowSec - Double((sampleIdx + 1) * 3600 + idx * 120),
                    profileUID: option.uid,
                    profileName: option.name,
                    nodeName: name,
                    nodeType: idx % 2 == 0 ? "VLESS" : "Trojan",
                    source: .manual,
                    requestedBytes: 3 * 1_048_576,
                    streams: 4,
                    downloadComplete: true,
                    downloadBytesPerSecond: Double(22 - idx * 3) * 1_048_576,
                    latencyMilliseconds: Double(35 + idx * 14),
                    jitterMilliseconds: 3.1,
                    headAttempts: 6,
                    headSuccesses: 6,
                    compositeScore: Double(90 - idx * 6)
                ))
            }
        }
        telemetryStore.recordHealthEvent(TelemetryHealthEvent(timestamp: nowSec - 60, profileUID: option.uid, nodeName: names[0], groupName: "PROXY", ok: false, delayMilliseconds: nil, failureKind: "probe_failed"))
        telemetryStore.recordHealthEvent(TelemetryHealthEvent(timestamp: nowSec - 10, profileUID: option.uid, nodeName: names[0], groupName: "PROXY", ok: false, delayMilliseconds: nil, failureKind: "probe_failed"))
        historyModeButton.performClick(nil)
        let histDeadline = ProcessInfo.processInfo.systemUptime + 5
        while historySummaries.isEmpty && ProcessInfo.processInfo.systemUptime < histDeadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        let historyGroups: [[(String, NSView)]] = [
            [("win24h", historyWin24hButton), ("win7d", historyWin7dButton), ("win30d", historyWin30dButton), ("winPeak", historyWinPeakButton), ("hAll", historySelectAllButton), ("hClear", historyClearSelectionButton), ("selOnly", historySelectedOnlyButton), ("hSearch", historySearch), ("clearHist", clearHistoryButton)]
        ]
        for width in [1240.0, 1080.0] {
            try save("native-history-dark-\(Int(width)).png", NSSize(width: width, height: width == 1080 ? 700 : 800), .darkAqua)
            var hErrors: [String] = []
            for group in historyGroups {
                for (name, view) in group where !view.isHidden {
                    let frame = rect(view)
                    if !NSContainsRect(rootView.bounds, frame) || frame.width < 20 || frame.height < 14 { hErrors.append("\(name):\(frame)") }
                }
                for i in 1..<group.count {
                    if rect(group[i-1].1).maxX > rect(group[i].1).minX + 1 { hErrors.append("overlap:\(group[i-1].0)/\(group[i].0)") }
                }
            }
            check("history toolbar fits at \(Int(width))", hErrors.isEmpty, hErrors.joined(separator: ";"))
            check("ten columns preserved in history at \(Int(width))", resultTable.tableColumns.count == 10)
        }
        check("history view populates summaries and applies health penalty", !historySummaries.isEmpty && historySummaries.contains(where: { $0.nodeName == names[0] && $0.healthPenalty > 0 }))
        liveModeButton.performClick(nil)
        window.appearance = NSAppearance(named: .darkAqua)
        nodeSearch.stringValue = "missing-fixture-node"; filterNodes(nil)
        check("empty search explains the empty list", visibleRows.isEmpty && !emptyStateLabel.isHidden && emptyStateLabel.stringValue == "当前筛选没有节点")
        nodeSearch.stringValue = ""; filterNodes(nil)
        check("clearing search restores the catalogue", visibleRows.count == names.count && emptyStateLabel.isHidden)
        let token = schedule.beginManualRun()!
        activeToken = token; busy = true; currentBatch = batch
        for i in rows.indices { rows[i].measurement = nil; rows[i].state = "等待" }
        runIdentities = Set(rows.map(\.identity))
        let identity = rows[4].identity
        runJobIdentity = [0: identity]
        sortColumnIdentifier = "score"; sortColumnAscending = false
        reloadVisibleRows(); updateControls(); rootView.layoutSubtreeIfNeeded()
        let before = visibleRows.map { rows[$0].identity }
        let job = MultiBatchJob(profileIdentity: option.id, nodeName: names[4], yamlSnapshot: Data("synthetic".utf8), index: 0, options: batch.options)
        receiveProgress(job, progress: MultiBatchProgress(phase: .head, receivedBytes: 0, expectedBytes: 1_048_576, bytesPerSecond: 0), token: token)
        check("head progress advances progress bar slightly", progressView.fraction > 0 && progressView.fraction < 0.05 && startButton.title.contains("测速"), "frac=\(progressView.fraction)")
        receiveProgress(job, progress: MultiBatchProgress(phase: .download, receivedBytes: 524_288, expectedBytes: 1_048_576, bytesPerSecond: 4_194_304), token: token)
        check("download progress shows intermediate throughput and byte progress", progressView.fraction > 0.04 && progressView.fraction < 0.1 && status.stringValue.contains("4.00 MiB/s"))
        let liveRowIndex = visibleRows.firstIndex(where: { rows[$0].identity == identity })!
        let liveSpeedCol = resultTable.column(withIdentifier: NSUserInterfaceItemIdentifier("speed"))
        let liveSpeedCell = resultTable.view(atColumn: liveSpeedCol, row: liveRowIndex, makeIfNecessary: true) as? MultiSpeedBarCellView
        check("live testing row cell reflects intermediate throughput and fraction", liveSpeedCell?.speedText == "4.00 MiB/s" && abs((liveSpeedCell?.fraction ?? 0) - 0.5) < 0.01)
        let phaseBeforeTick = testingMotionPhase
        tickTestingMotion()
        check("testing motion advances phase and keeps pulse active", testingMotionPhase > phaseBeforeTick && progressView.isMeasuring)
        let payload: [String: Any] = ["version": 1, "node_name": names[4], "node_type": "VLESS", "head_attempts": 6, "head_successes": 6, "latency_ms": 42, "jitter_ms": 4, "expected_bytes": 1_048_576, "received_bytes": 1_048_576, "download_complete": true, "download_bytes_per_second": 18_720_000]
        receive(job, result: .success([String(data: try JSONSerialization.data(withJSONObject: payload), encoding: .utf8)!]), token: token)
        check("receiving a score preserves screen order", before == visibleRows.map { rows[$0].identity })
        check("champion updates independently of table position", champNodeLabel.stringValue == names[4])
        check("numeric result is final without count-up", champSpeedLabel.stringValue == String(format: "%.2f", 18_720_000.0 / 1_048_576))
        check("progress reports a real completed node", abs(progressView.fraction - 0.1) < 0.001)
        check("progress has one finite transition", progressView.layer?.sublayers?.first?.sublayers?.first?.animation(forKey: "progress")?.duration == 0.45)
        try save("native-testing-1240.png", NSSize(width: 1240, height: 800), .darkAqua)
        let feedbackDeadline = ProcessInfo.processInfo.systemUptime + 1
        while feedbackTimer != nil && ProcessInfo.processInfo.systemUptime < feedbackDeadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        check("champion feedback stops after its finite transition", feedbackTimer == nil && champCardView.crownPulseIntensity == 0)
        FixtureMotion.reduced = true
        progressView.setFraction(0.7); pulseChampionFeedback()
        check("reduced motion removes the progress animation", progressView.layer?.sublayers?.first?.sublayers?.first?.animationKeys()?.isEmpty ?? true)
        tickTestingMotion()
        check("reduced motion preserves progress and disables pulse", progressView.fraction == 0.7 && feedbackTimer == nil && champCardView.crownPulseIntensity == 0 && testingMotionTimer == nil && !progressView.isMeasuring)
        busy = false; updateControls()
        let checkView = resultTable.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSButton
        check("node checkbox re-enables after testing", checkView?.isEnabled == true)
        currentBatch = nil; rows = multiPreviewRows(batch); reloadVisibleRows(); updateControls()
        check("fresh preview does not inherit old progress", progressView.isHidden && progressView.fraction == 0)

        // State machine checks: switchingProfile / applying champion pill, busy table selection guard, and stop during switchingProfile.
        for i in 0..<5 {
            rows[i].measurement = VerifiedMeasurement(nodeName: names[i], nodeType: "VLESS", headAttempts: 6, headSuccesses: 6, latencyMilliseconds: Double(40 + i * 10), jitterMilliseconds: 3.0, expectedBytes: 1_048_576, receivedBytes: 1_048_576, downloadComplete: true, downloadBytesPerSecond: Double(10 + i * 3) * 1_048_576)
            rows[i].state = "有效"
        }
        reloadVisibleRows()
        check("heroOrHighlightedRow uses highest score even before rows sort", heroOrHighlightedRow()?.nodeName == names[4])
        busy = true; currentBatch = nil; switchingProfile = true; updateControls()
        check("champion badge distinguishes runtime profile switch", champReadyLabel.stringValue == "● 正在热切换订阅")
        status.stringValue = "正在通过 Clash Verge 运行时补丁切换 ‘示例订阅’…"
        resultTable.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification, object: resultTable))
        check("busy selection change does not overwrite active status", status.stringValue == "正在通过 Clash Verge 运行时补丁切换 ‘示例订阅’…")
        stop(nil)
        check("stop cancels switchingProfile and clears busy", !switchingProfile && !busy && status.stringValue == "已停止热切换订阅；未继续应用节点。")
        busy = true; applying = true; updateControls()
        check("champion badge distinguishes node apply", champReadyLabel.stringValue == "● 正在切换节点")
        applying = false; busy = false; updateControls()

        // refreshAfterProfileSwitch preserves measured rows and updates registry/selectionPreview current flag & registry snapshot.
        let switchRoot = root
        let profilesDir = switchRoot.appendingPathComponent("profiles", isDirectory: true)
        try FileManager.default.createDirectory(at: profilesDir, withIntermediateDirectories: true)
        let yamlA = "proxies:\n  - {name: A1, type: ss, server: 1.1.1.1, port: 443, cipher: aes-128-gcm, password: p}\n"
        let yamlB = "proxies:\n  - {name: B1, type: vless, server: 2.2.2.2, port: 443, uuid: 11111111-1111-1111-1111-111111111111}\n"
        try yamlA.write(to: profilesDir.appendingPathComponent("pA.yaml"), atomically: true, encoding: .utf8)
        try yamlB.write(to: profilesDir.appendingPathComponent("pB.yaml"), atomically: true, encoding: .utf8)
        let profilesYaml = switchRoot.appendingPathComponent("profiles.yaml")
        func writeProfilesYaml(current: String) throws {
            let text = """
            current: \(current)
            items:
              - uid: uidA
                type: remote
                name: SubA
                file: pA.yaml
              - uid: uidB
                type: remote
                name: SubB
                file: pB.yaml
            """
            try text.write(to: profilesYaml, atomically: true, encoding: .utf8)
        }
        try writeProfilesYaml(current: "uidA")
        let initialReg = try ProfileRegistry.options(root: switchRoot)
        let optA = initialReg.first(where: { $0.uid == "uidA" })!
        let optB = initialReg.first(where: { $0.uid == "uidB" })!
        let initialBatch = try multiPrepare(root: switchRoot, registry: initialReg, selected: [optA.id, optB.id],
                                            options: MultiBatchOptions(downloadBytes: 1_048_576, streams: 2, latencyTimeout: "3s", downloadTimeout: "3s"),
                                            parallel: 2, previewOnly: true)
        registry = initialReg; selected = [optA.id, optB.id]; selectionPreview = initialBatch
        rows = multiPreviewRows(initialBatch)
        nodeSelection = Set(rows.map(\.identity))
        rows[1].measurement = VerifiedMeasurement(nodeName: "B1", nodeType: "VLESS", headAttempts: 6, headSuccesses: 6, latencyMilliseconds: 25, jitterMilliseconds: 2, expectedBytes: 20_971_520, receivedBytes: 20_971_520, downloadComplete: true, downloadBytesPerSecond: 15_728_640)
        rows[1].state = "有效"
        let bSnap = initialBatch.profiles.first(where: { $0.option.uid == "uidB" })!
        pendingWinner = MultiPendingWinner(profile: bSnap, node: "B1", measurement: rows[1].measurement!)
        reloadVisibleRows(); updateControls()
        try writeProfilesYaml(current: "uidB")
        cancelled = false
        refreshAfterProfileSwitch()
        let switchDeadline = ProcessInfo.processInfo.systemUptime + 5
        while (busy || groupRefreshInFlight || registry.first(where: { $0.isCurrent })?.uid != "uidB") && ProcessInfo.processInfo.systemUptime < switchDeadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        let freshReg = try ProfileRegistry.options(root: switchRoot)
        let freshPrepare = try multiPrepare(root: switchRoot, registry: freshReg, selected: [optA.id, optB.id],
                                            options: initialBatch.options, parallel: 2, previewOnly: true)
        check("refreshAfterProfileSwitch updates current profile", registry.first(where: { $0.isCurrent })?.uid == "uidB")
        check("refreshAfterProfileSwitch preserves measured rows", rows.count == 2 && rows[1].measurement?.receivedBytes == 20_971_520 && pendingWinner?.node == "B1")
        check("refreshAfterProfileSwitch keeps selectionPreview revalidatable", selectionPreview.map { multiSameSnapshots($0, freshPrepare) } == true)
        let pillsBefore = subPillsStack.arrangedSubviews.map { ObjectIdentifier($0) }
        topNBox.stringValue = "1"
        selectTopNNodes(nil)
        let topNStatus = status.stringValue
        applicationDidBecomeActive(Notification(name: NSApplication.didBecomeActiveNotification))
        let immediateNotBlocked = !groupRefreshInFlight && startButton.isEnabled && funnelButton.isEnabled && champQuickSwitchButton.isEnabled
        _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.08))
        check("applicationDidBecomeActive does not block buttons", immediateNotBlocked)
        check("applicationDidBecomeActive preserves selectTopN status", status.stringValue == topNStatus && topNStatus.contains("已勾选当前列表前 1 个节点"))
        copyResults(nil)
        let exportStatus = status.stringValue
        applicationDidBecomeActive(Notification(name: NSApplication.didBecomeActiveNotification))
        _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.08))
        check("applicationDidBecomeActive preserves copyResults status", status.stringValue == exportStatus && exportStatus.contains("已复制结果"))
        let pillsAfter = subPillsStack.arrangedSubviews.map { ObjectIdentifier($0) }
        check("rebuildSubscriptionPills reuses unchanged pills", !pillsBefore.isEmpty && pillsBefore == pillsAfter)
        clearSortColumn()
        if let scoreCol = resultTable.tableColumns.first(where: { $0.identifier.rawValue == "score" }) {
            tableView(resultTable, didClick: scoreCol)
            let descDir = (scoreCol.headerCell as? MultiTableHeaderCell)?.sortDirection
            tableView(resultTable, didClick: scoreCol)
            let ascDir = (scoreCol.headerCell as? MultiTableHeaderCell)?.sortDirection
            tableView(resultTable, didClick: scoreCol)
            let thirdClickDir = (scoreCol.headerCell as? MultiTableHeaderCell)?.sortDirection
            let thirdClickReset = (sortColumnIdentifier == nil && thirdClickDir == 0)
            check("table header 3-state sort cycle displays, reverses, and resets to default rank",
                  descDir == -1 && ascDir == 1 && thirdClickReset,
                  "desc=\(String(describing: descDir)) asc=\(String(describing: ascDir)) third=\(String(describing: thirdClickDir))")
        } else {
            check("table header displays and clears sort direction indicator", false, "missing score column")
        }
        // Tray background run checks: close hides to tray without cancelling busy/scheduled state, reopen restores, true quit stops busy or exits idle.
        setMinimizeToTrayOnClose(true)
        check("tray mode disables terminate-after-last-window", !applicationShouldTerminateAfterLastWindowClosed(NSApp) && trayMinimizeButton.state == .on && trayMinimizeItem.state == .on)
        window.orderFront(nil)
        busy = true; cancelled = false; updateControls()
        let closeWhileBusyInTray = windowShouldClose(window)
        check("windowShouldClose hides to tray without stopping busy run", !closeWhileBusyInTray && isHiddenInTray && !window.isVisible && !closed && busy && !cancelled)
        menuNeedsUpdate(trayMenu)
        check("tray menu reflects hidden busy state", trayToggleWindowItem.title == "显示主窗口" && trayStopRunItem.isEnabled && trayStatusItem.title.contains("测速中"))
        let termWhileBusy = applicationShouldTerminate(NSApp)
        check("applicationShouldTerminate wakes window and cancels while busy", termWhileBusy == .terminateCancel && !isHiddenInTray && window.isVisible && cancelled)
        busy = false; cancelled = false; updateControls()
        hideToTrayPressed(nil)
        check("hideToTrayPressed hides window while keeping app alive", isHiddenInTray && !window.isVisible && !closed)
        _ = applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
        check("applicationShouldHandleReopen restores main window", !isHiddenInTray && window.isVisible && trayToggleWindowItem.title == "隐藏到托盘")
        // UX polish checks: crisp scheduleStatus, >4 subscription pills, actionable empty states, Cmd+F focus.
        disarmActiveSchedule()
        check("scheduleStatus is crisp and preserves tooltip", scheduleStatus.stringValue == "定时未启用 · 支持托盘后台" && (scheduleStatus.toolTip?.contains("退出应用后停止") == true))
        let sixOptions = (1...6).map { idx in ProfileOption(uid: "u\(idx)", name: "订阅\(idx)", path: "/tmp/u\(idx).yaml", isCurrent: idx == 1) }
        registry = sixOptions
        selected = []
        selectionPreview = nil
        nodeSelection = nil
        rows = []; visibleRows = []
        resultTable.reloadData()
        updateControls()
        check("rebuildSubscriptionPills renders all 6 subscriptions", subPillsStack.arrangedSubviews.count == 6)
        check("empty state shows actionable current & all buttons", !emptyStateStack.isHidden && !emptyStatePrimaryButton.isHidden && emptyStatePrimaryButton.title == "勾选当前订阅" && !emptyStateSecondaryButton.isHidden && emptyStateIconView.image != nil)
        try save("native-empty-dark-1240.png", NSSize(width: 1240, height: 800), .darkAqua)
        // Active Clash node indicator, live filter counts, context menu, Space toggle, copy summary, and retest restore checks.
        registry = [option]; selected = [option.id]; selectionPreview = batch
        rows = multiPreviewRows(batch); nodeSelection = Set(rows.map(\.identity))
        for i in 0..<5 {
            rows[i].measurement = VerifiedMeasurement(nodeName: names[i], nodeType: i % 2 == 0 ? "VLESS" : "Trojan", headAttempts: 6, headSuccesses: 6, latencyMilliseconds: Double(38 + i * 17), jitterMilliseconds: 4.2, expectedBytes: 1_048_576, receivedBytes: 1_048_576, downloadComplete: true, downloadBytesPerSecond: Double(20 - i * 2) * 1_048_576)
            rows[i].state = "有效"
        }
        rows[8].state = "无效"; rows[9].state = "无效"
        let fakeController = MultiControllerIdentity(path: "/tmp/synthetic.sock", device: 1, inode: 1)
        let fakeGroup = ProxyGroup(name: "Proxy", now: names[0], all: names)
        groupContext = MultiGroupContext(controller: fakeController, profile: profile, groups: [fakeGroup])
        groupPopup.removeAllItems()
        groupPopup.addItem(withTitle: "请选择当前订阅策略组")
        groupPopup.addItem(withTitle: "Proxy  [当前: \(names[0])]")
        groupPopup.selectItem(at: 1)
        reloadVisibleRows(); updateControls()
        try save("native-active-dark-1240.png", NSSize(width: 1240, height: 800), .darkAqua)
        let activeRowView = resultTable.rowView(atRow: 0, makeIfNecessary: true) as? MultiResultRowView
        check("active Clash node highlights table row and hero pill", activeClashNodeIdentity() == rows[0].identity && activeRowView?.isCurrentActiveNode == true && champReadyLabel.stringValue == "● 当前使用中")
        check("hero uses localized title and telemetry strip", champTagLabel?.stringValue == "最优路由" && champTelemetryStrip.items.count == 3)
        check("live filter pills display accurate counts", filterValidButton.title == "仅有效 5" && filterFailedButton.title == "失败 2")
        check("window fitting width stays within 1080 minimum", rootView.fittingSize.width <= 1080.0, "fitting:\(rootView.fittingSize)")
        // Context menu + Space toggle + copy summary
        resultTable.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        menuNeedsUpdate(rowMenu)
        check("context menu enables row actions in live mode", rowMenuSwitchItem.isEnabled && rowMenuCheckOnlyItem.isEnabled && !rowMenuCheckOnlyItem.isHidden && rowMenuJumpLiveItem.isHidden)
        let spaceHandled = toggleSelectedRowWithSpace()
        check("Space key toggles selected node check state", spaceHandled && nodeSelection?.contains(rows[1].identity) == false)
        _ = toggleSelectedRowWithSpace()
        contextCheckOnlyRow(nil)
        check("contextCheckOnlyRow isolates single node selection", nodeSelection == [rows[1].identity])
        contextCopyRowSummary(nil)
        check("contextCopyRowSummary writes readable telemetry summary", (NSPasteboard.general.string(forType: .string)?.contains(names[1]) == true) && status.stringValue.contains("测速摘要"))
        // Non-destructive 20M retest restores prior settings & selection on abort
        nodeSelection = Set(rows.map(\.identity))
        parallelBox.stringValue = "10"; modePopup.selectItem(at: 0); sizePopup.selectItem(at: 4)
        pendingRetestRestore = (nodeSelection, "10", 0, 4)
        nodeSelection = [rows[0].identity]; parallelBox.stringValue = "1"; modePopup.selectItem(at: 1); sizePopup.selectItem(at: sizeValues.firstIndex(of: 20 * 1_048_576)!)
        if let prevTok = activeToken { _ = schedule.finishRun(prevTok, now: TestSchedule.monotonicNow()); activeToken = nil }
        let restoreTok = schedule.beginManualRun()!
        activeToken = restoreTok; busy = true
        abort(restoreTok, "复测完成")
        check("retest abort restores prior nodeSelection and settings", nodeSelection?.count == rows.count && parallelBox.stringValue == "10" && modePopup.indexOfSelectedItem == 0 && sizePopup.indexOfSelectedItem == 4)
        // Filter empty state + resetFilters action
        groupContext = nil; groupPopup.removeAllItems(); groupPopup.addItem(withTitle: "请选择当前订阅策略组")
        registry = [optA, optB]; selected = [optA.id, optB.id]; selectionPreview = freshPrepare
        rows = multiPreviewRows(freshPrepare); nodeSelection = Set(rows.map(\.identity))
        nodeSearch.stringValue = "nonexistent-node-xyz"
        reloadVisibleRows(); updateControls()
        check("filter empty state shows reset button", !emptyStateStack.isHidden && emptyStatePrimaryButton.title == "重置筛选条件")
        emptyStatePrimaryPressed(nil)
        check("emptyStatePrimaryPressed resets search filter", nodeSearch.stringValue.isEmpty && !visibleRows.isEmpty && emptyStateStack.isHidden)
        focusSearchField(nil)
        check("focusSearchField focuses nodeSearch in live mode", window.firstResponder === nodeSearch || window.firstResponder === nodeSearch.currentEditor())
        // Default initial profile selection: current profile first, fallback to first, empty -> empty
        let optNonCur = ProfileOption(uid: "uid-first", name: "首项订阅", path: "/fixture/1.yaml", isCurrent: false)
        let optCur = ProfileOption(uid: "uid-cur", name: "当前订阅", path: "/fixture/2.yaml", isCurrent: true)
        check("defaultInitialProfileSelection prefers current profile",
              defaultInitialProfileSelection(from: [optNonCur, optCur]) == Set([optCur.id]))
        check("defaultInitialProfileSelection falls back to first when none current",
              defaultInitialProfileSelection(from: [optNonCur]) == Set([optNonCur.id]))
        check("defaultInitialProfileSelection handles empty registry",
              defaultInitialProfileSelection(from: []).isEmpty)

        // TUN detection & non-blocking banner layout checks (1080 & 1240)
        let tunDir = switchRoot.appendingPathComponent("tun-fixtures", isDirectory: true)
        try FileManager.default.createDirectory(at: tunDir, withIntermediateDirectories: true)
        check("readTunEnabled returns nil when files missing", ProfileRegistry.readTunEnabled(root: tunDir) == nil)
        try "port: 7890\ntun:\n  enable: true # comment\n  stack: gvisor\n".write(
            to: tunDir.appendingPathComponent("clash-verge.yaml"), atomically: true, encoding: .utf8)
        check("readTunEnabled detects clash-verge.yaml tun.enable=true", ProfileRegistry.readTunEnabled(root: tunDir) == true)
        try "tun:\n  enable: false\n".write(
            to: tunDir.appendingPathComponent("clash-verge.yaml"), atomically: true, encoding: .utf8)
        check("readTunEnabled detects clash-verge.yaml tun.enable=false", ProfileRegistry.readTunEnabled(root: tunDir) == false)
        try "tun: { enable: true, stack: system }\n".write(
            to: tunDir.appendingPathComponent("clash-verge.yaml"), atomically: true, encoding: .utf8)
        check("readTunEnabled detects inline tun mapping", ProfileRegistry.readTunEnabled(root: tunDir) == true)
        try FileManager.default.removeItem(at: tunDir.appendingPathComponent("clash-verge.yaml"))
        try "enable_tun_mode: true\n".write(
            to: tunDir.appendingPathComponent("verge.yaml"), atomically: true, encoding: .utf8)
        check("readTunEnabled falls back to verge.yaml enable_tun_mode", ProfileRegistry.readTunEnabled(root: tunDir) == true)
        let realTun = tunDir.appendingPathComponent("real-tun.yaml")
        try "tun:\n  enable: true\n".write(to: realTun, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: tunDir.appendingPathComponent("clash-verge.yaml"), withDestinationURL: realTun)
        try FileManager.default.removeItem(at: tunDir.appendingPathComponent("verge.yaml"))
        check("readTunEnabled rejects symlinked clash-verge.yaml", ProfileRegistry.readTunEnabled(root: tunDir) == nil)

        updateTunNoticeBanner(true)
        window.setContentSize(NSSize(width: 1080, height: 700))
        rootView.layoutSubtreeIfNeeded()
        check("TUN banner expands visibly without breaking 1080 layout",
              !tunNoticeBanner.isHidden && abs(tunNoticeBanner.frame.height - 30) < 1 && rootView.fittingSize.width <= 1080)
        updateTunNoticeBanner(false)
        rootView.layoutSubtreeIfNeeded()
        check("TUN banner collapses cleanly when disabled",
              tunNoticeBanner.isHidden && tunNoticeBanner.frame.height < 1)

        // TSV export payload & non-modal export test
        let livePayload = buildTSVExportPayload()
        check("buildTSVExportPayload builds live TSV payload",
              livePayload != nil && livePayload!.filename == "clash-speed-results.tsv" && !livePayload!.isHistory && livePayload!.content.contains("原序号\t订阅"))
        exportTSVFile(nil)
        check("exportTSVFile updates status and copies payload", status.stringValue.contains("已导出 TSV 并复制到剪贴板"))

        // Patrol feature explanation tooltip & popover check
        let patrolTip = patrolButton.toolTip ?? ""
        check("patrol button tooltip explains feature and daily quota",
              patrolTip.contains("智能巡检") && patrolTip.contains("分钟") && patrolTip.contains("晚高峰") && patrolTip.contains("不会自动切换"))
        check("patrol info button shares feature explanation tooltip",
              (patrolInfoButton.toolTip ?? "").contains("智能巡检"))
        togglePatrolInfoPopover(nil)
        check("patrol info popover builds readable explanation view",
              patrolInfoPopover?.contentViewController?.view != nil && (patrolInfoPopover?.contentSize.width ?? 0) >= 300)

        // History leaderboard multi-selection (native multi-row + checkbox + Space + Cmd+C + context menu + TSV subset)
        historyModeButton.performClick(nil)
        let histMultiDeadline = ProcessInfo.processInfo.systemUptime + 5
        while historySummaries.count < 2 && ProcessInfo.processInfo.systemUptime < histMultiDeadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        check("history mode enables native table multiple selection",
              viewMode == .history && resultTable.allowsMultipleSelection && resultTable.tableColumns.first?.title == "选择")
        resultTable.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false)
        let toggledHistSpace = toggleSelectedRowWithSpace()
        check("Space key batch-checks multiple highlighted history rows",
              toggledHistSpace && historySelection.count == 2 && historyCountLabel.stringValue.contains("已选 2 /"))
        updateRowContextMenu()
        check("history context menu shows batch actions for multi-selection",
              rowMenuRetestItem.title.contains("批量 20MiB") && rowMenuJumpLiveItem.title.contains("同步到实时队列") && rowMenuCopyNameItem.title.contains("(2 个)"))
        let copiedMultiHist = copySelectedRowWithShortcut()
        let pbMulti = NSPasteboard.general.string(forType: .string) ?? ""
        check("Cmd+C copies all multi-selected history node names",
              copiedMultiHist && pbMulti.split(separator: "\n").count == 2)
        let histTsv = buildTSVExportPayload()
        check("history TSV export narrows to checked subset when selected",
              histTsv != nil && histTsv!.isHistory && histTsv!.content.split(separator: "\n").count == 3)
        historySelectAllVisible(nil)
        check("historySelectAllVisible selects every visible candidate",
              historySelection.count == historyVisibleIndices.count)
        historyClearSelection(nil)
        check("historyClearSelection clears all checked history candidates",
              historySelection.isEmpty && historyCountLabel.stringValue.hasSuffix("候选"))
        liveModeButton.performClick(nil)
        check("returning to live mode restores single-row selection policy",
              viewMode == .live && !resultTable.allowsMultipleSelection)

        // Verify region quick-filter strip auto-hides chips for <2 regions, shows chips for multi-region lists,
        // and supports instant probe, metadata auto-exclude, and autopilot activity log
        check("region chips auto-hide when fewer than 2 non-other regions exist",
              regionStripView?.isHidden == false && !probeButton.isHidden && regionChipsStack.arrangedSubviews.isEmpty)
        registry = [option]; selected = [option.id]; selectionPreview = batch
        rows = multiPreviewRows(batch); nodeSelection = Set(rows.map(\.identity))
        reloadVisibleRows(); updateControls()
        check("region strip and probe button show all multi-region chips in live mode",
              regionStripView?.isHidden == false && !probeButton.isHidden && regionChipsStack.arrangedSubviews.count >= 5)
        let hkChip = regionChipsStack.arrangedSubviews.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "HK" }
        check("HK region chip exists and filters live table to Hong Kong nodes", {
            guard let chip = hkChip else { return false }
            chip.performClick(nil)
            let onlyHK = visibleRows.count == 2 && visibleRows.allSatisfy { rows[$0].region == .hk }
            let showsOnlyFilteredBtn = !selectOnlyFilteredButton.isHidden && selectOnlyFilteredButton.title == "仅勾这 2 项"
            selectOnlyFilteredButton.performClick(nil)
            let narrowedSel = nodeSelection?.count == 2 && visibleRows.allSatisfy { nodeSelection?.contains(rows[$0].identity) == true }
            chip.performClick(nil) // toggle back to all
            let restored = visibleRows.count == names.count && activeRegionFilter == nil
            nodeSelection = Set(rows.map(\.identity)); updateControls()
            return onlyHK && showsOnlyFilteredBtn && narrowedSel && restored
        }())
        rows[8].probeAlive = false; rows[8].state = "不可用"
        rows[9].probeAlive = false; rows[9].state = "不可用"
        reloadVisibleRows(); updateControls()
        let showsUncheckDead = !uncheckDeadButton.isHidden && uncheckDeadButton.title == "剔除 2 死节点"
        uncheckDeadButton.performClick(nil)
        check("uncheckDeadButton prunes dead nodes in one click",
              showsUncheckDead && nodeSelection?.count == names.count - 2 && uncheckDeadButton.isHidden)
        let metaRows = [
            MultiRow(identity: MultiIdentity(profile: option.id, node: "剩余流量：120GB"), profileName: "sub", nodeName: "剩余流量：120GB", index: 0, measurement: nil, state: "待测速"),
            MultiRow(identity: MultiIdentity(profile: option.id, node: "电报群：t.me/test"), profileName: "sub", nodeName: "电报群：t.me/test", index: 1, measurement: nil, state: "待测速"),
            MultiRow(identity: MultiIdentity(profile: option.id, node: "HK 香港 01"), profileName: "sub", nodeName: "HK 香港 01", index: 2, measurement: nil, state: "待测速"),
        ]
        let defaultSel = multiDefaultNodeSelection(metaRows)
        check("multiDefaultNodeSelection auto-skips metadata pseudo-nodes when real nodes exist",
              defaultSel.count == 1 && defaultSel.contains(metaRows[2].identity))
        let onlyMetaSel = multiDefaultNodeSelection(Array(metaRows.prefix(2)))
        check("multiDefaultNodeSelection falls back to all when every node is metadata",
              onlyMetaSel.count == 2)
        var probedRows = [
            MultiRow(identity: MultiIdentity(profile: option.id, node: "SG-Dead"), profileName: "sub", nodeName: "SG-Dead", index: 0, measurement: nil, state: "不可用", probeLatencyMs: 0, probeJitterMs: 0, probeHeadAttempts: 3, probeHeadSuccesses: 0, probeAlive: false, probeNodeType: "VMess"),
            MultiRow(identity: MultiIdentity(profile: option.id, node: "US-Slow"), profileName: "sub", nodeName: "US-Slow", index: 1, measurement: nil, state: "存活", probeLatencyMs: 185.0, probeJitterMs: 12.0, probeHeadAttempts: 3, probeHeadSuccesses: 3, probeAlive: true, probeNodeType: "VLESS"),
            MultiRow(identity: MultiIdentity(profile: option.id, node: "HK-Fast"), profileName: "sub", nodeName: "HK-Fast", index: 2, measurement: nil, state: "存活", probeLatencyMs: 32.5, probeJitterMs: 2.1, probeHeadAttempts: 3, probeHeadSuccesses: 3, probeAlive: true, probeNodeType: "Trojan"),
        ]
        probedRows = multiRank(probedRows)
        check("multiRank sorts alive probed nodes by lowest latency ahead of dead nodes",
              probedRows.map(\.nodeName) == ["HK-Fast", "US-Slow", "SG-Dead"])
        autopilotEventLog.append(TelemetryAutopilotEvent(timestamp: Date().timeIntervalSince1970, kind: "switch", summary: "巡检托管已自动切优：HK-Fast"))
        togglePatrolInfoPopover(nil)
        check("patrol popover opens cleanly with autopilot activity log populated",
              patrolInfoPopover != nil && autopilotEventLog.events.count == 1)
        patrolInfoPopover?.close(); patrolInfoPopover = nil

        rows = probedRows
        updateChampionCard()
        check("probed-only hero shows latency ms KPI instead of blank MiB/s",
              champSpeedLabel.stringValue == "32.5" && champSpeedUnitLabel.stringValue == "ms · 0流量探活")
        let dupA = ProfileOption(uid: "subA0001", name: "同名订阅", path: "/tmp/a.yaml", isCurrent: false)
        let dupB = ProfileOption(uid: "subB0002", name: "同名订阅", path: "/tmp/b.yaml", isCurrent: true)
        let uniq = ProfileOption(uid: "uniq0003", name: "sub", path: "/tmp/c.yaml", isCurrent: false)
        let savedRegistry = registry
        registry = [dupA, dupB, uniq]
        check("compactProfileName disambiguates duplicates with 4-char uid and strips uid on unique names",
              compactProfileName(forProfileID: dupA.id) == "同名订阅 · subA" &&
              compactProfileName(forProfileID: dupB.id) == "同名订阅 · subB" &&
              compactProfileName(forProfileID: uniq.id) == "sub")
        registry = savedRegistry
        window.setContentSize(NSSize(width: 1080, height: 700))
        updateCompactLayout()
        rootView.layoutSubtreeIfNeeded()
        check("patrolStatusLabel remains visible and compact at 1080px width",
              !patrolStatusLabel.isHidden && patrolStatusLabel.stringValue.contains("MiB") && rootView.fittingSize.width <= 1080.0)
        check("multiDisplayNodeName strips tofu TW flag while preserving label or [TW] fallback",
              multiDisplayNodeName("🇹🇼 台湾 | 避免晚高峰使用") == "台湾 | 避免晚高峰使用" &&
              multiDisplayNodeName("🇹🇼 01") == "[TW] 01" &&
              multiDisplayNodeName("🇯🇵 日本东京 01") == "🇯🇵 日本东京 01")
        check("multiVisibleRows supports multi-token search across node, protocol, and region",
              multiVisibleRows(probedRows, query: "hk trojan").count == 1 &&
              multiVisibleRows(probedRows, query: "美国 vless").count == 1)
        check("startButton requires Cmd+Return instead of bare Return",
              startButton.keyEquivalent == "\r" && startButton.keyEquivalentModifierMask == [.command])
        nodeSearch.stringValue = "nomatch_r8"
        reloadVisibleRows()
        let escCleared = handleTableEscapeKey()
        check("Esc clears active search/region/status filters on live table",
              escCleared && nodeSearch.stringValue.isEmpty && visibleRows.count == rows.count)
        toggleShortcutsPopover(nil)
        check("Cmd+/ shortcuts cheat-sheet popover opens cleanly",
              shortcutsPopover != nil && shortcutsPopover?.isShown == true)
        shortcutsPopover?.close(); shortcutsPopover = nil
        nodeSearch.stringValue = "hk"
        reloadVisibleRows(); updateControls()
        check("nodeCount pill displays filtered match count when narrowed",
              nodeCount.stringValue.contains("筛出") && nodeCount.stringValue.contains("已勾"))
        _ = handleTableEscapeKey()
        resultTable.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        updateRowContextMenu()
        check("live context menu exposes 0-traffic single-node probe and region filter",
              !rowMenuProbeItem.isHidden && rowMenuProbeItem.isEnabled &&
              !rowMenuFilterRegionItem.isHidden && rowMenuFilterRegionItem.title.contains("香港"))
        if let bigSizeIdx = sizeValues.firstIndex(of: 20 * 1_048_576) {
            let prevSizeIdx = sizePopup.indexOfSelectedItem
            let prevRows = rows; let prevSel = nodeSelection
            let bigRows = (0..<30).map { i in
                MultiRow(identity: MultiIdentity(profile: option.id, node: "N\(i)"), profileName: "sub", nodeName: "N\(i)", index: i, measurement: nil, state: "待测速")
            }
            rows = bigRows; nodeSelection = Set(bigRows.map(\.identity))
            sizePopup.selectItem(at: bigSizeIdx); updateControls()
            let warnsHighTraffic = trafficEstimate.stringValue.contains("建议改用智能优选")
            sizePopup.selectItem(at: prevSizeIdx); rows = prevRows; nodeSelection = prevSel; updateControls()
            check("trafficEstimate flags >=500 MiB selections in amber with funnel suggestion", warnsHighTraffic)
        }
        let savedRegSolo = registry; let savedSelSolo = selected; let savedPreviewSolo = selectionPreview; let savedRowsSolo = rows
        registry = [dupA, dupB, uniq]; selected = Set([dupA.id, dupB.id, uniq.id])
        soloOrRestoreProfile(at: 1)
        let soloedOne = (selected == [dupB.id])
        cancelLaunchChecks(); busy = false
        soloOrRestoreProfile(at: 1)
        let restoredAll = (selected.count == 3)
        cancelLaunchChecks(); busy = false
        registry = savedRegSolo; selected = savedSelSolo; selectionPreview = savedPreviewSolo; rows = savedRowsSolo
        reloadVisibleRows(); updateControls()
        check("soloOrRestoreProfile toggles single-subscription solo and restores all", soloedOne && restoredAll)
        check("healthStatusPill supports native accessibilityPerformPress",
              healthStatusPill.accessibilityPerformPress())
        updateTrayMenu()
        check("tray menu populates Top-3 quick-switch candidates and probed hero summary",
              !trayQuickSwitchSubmenu.autoenablesItems &&
              !trayHeroItem.isHidden && trayHeroItem.title.contains("探活最快") &&
              trayQuickSwitchMenuItem.isEnabled && trayQuickSwitchSubmenu.items.count == 2 &&
              trayQuickSwitchSubmenu.items[0].title.contains("HK-Fast"))

        // Option-2 & Engine truth checks: honest hero on untested rows, endpoint dedup, session cache, failure labels, friendly names
        let savedRowsTruth = rows; let savedGroupTruth = groupContext
        groupContext = nil
        let untestedA = MultiRow(identity: MultiIdentity(profile: dupA.id, node: "Shared-HK"), profileName: "SubA", nodeName: "Shared-HK", index: 0, measurement: nil, state: "待测速", endpointHash: "0123456789abcdef")
        let untestedB = MultiRow(identity: MultiIdentity(profile: dupB.id, node: "Shared-HK"), profileName: "SubB", nodeName: "Shared-HK", index: 1, measurement: nil, state: "待测速", endpointHash: "0123456789abcdef")
        let untestedC = MultiRow(identity: MultiIdentity(profile: uniq.id, node: "Unique-JP"), profileName: "SubC", nodeName: "Unique-JP", index: 2, measurement: nil, state: "待测速", endpointHash: "fedcba9876543210")
        rows = [untestedA, untestedB, untestedC]
        resultTable.deselectAll(nil)
        updateChampionCard()
        check("untested catalogue never promotes arbitrary first row as verified best",
              heroOrHighlightedRow() == nil && champQuickSwitchButton.isHidden && champNodeLabel.stringValue == "等待测速")
        let dedupRes = multiComputeEndpointDedup(rows: rows, currentProfileID: dupB.id, activeIdentity: nil)
        check("multiComputeEndpointDedup collapses duplicate endpoints preferring current profile",
              dedupRes.hiddenDuplicateCount == 1 && dedupRes.representativeIDs.contains(untestedB.identity) &&
              dedupRes.hiddenIDs.contains(untestedA.identity) && dedupRes.duplicateCountByID[untestedB.identity] == 2)
        check("humanFailureLabel classifies worker failure codes clearly",
              VerifiedMeasurement.humanFailureLabel(for: "http_blocked") == "测速站拒绝" &&
              VerifiedMeasurement.humanFailureLabel(for: "unreachable") == "连不上" &&
              VerifiedMeasurement.humanFailureLabel(for: "timeout") == "下载超时" &&
              VerifiedMeasurement.humanFailureLabel(for: "truncated") == "连接中断" &&
              VerifiedMeasurement.humanFailureLabel(for: "unsupported") == "协议不支持")
        check("multiFriendlyProfileName shortens random hash names without altering normal names",
              multiFriendlyProfileName("kZNhBPYFVJEgMZ_8W7_Naci8gB-Zwxva") == "订阅·kZNh…wxva" &&
              multiFriendlyProfileName("赔钱机场") == "赔钱机场")
        let tcMeasure = VerifiedMeasurement(nodeName: "N1", nodeType: "VLESS", headAttempts: 6, headSuccesses: 6,
                                            latencyMilliseconds: 50, jitterMilliseconds: 3, expectedBytes: 32 * 1_048_576,
                                            receivedBytes: 8 * 1_048_576, downloadComplete: true,
                                            downloadBytesPerSecond: 10 * 1_048_576, timeCapped: true)
        check("timeCapped steady-state VerifiedMeasurement computes valid score cleanly",
              (tcMeasure.score ?? 0) > 60.0)
        rows = savedRowsTruth; groupContext = savedGroupTruth

        let termWhileIdle = applicationShouldTerminate(NSApp)
        check("applicationShouldTerminate exits cleanly when idle", termWhileIdle == .terminateNow && closed)
        window.close()
        return checks
    }
}
@main struct NativeGraphiteReview {
    static func main() throws {
        let app = NSApplication.shared; app.setActivationPolicy(.prohibited)
        let delegate = MultiAppDelegate()
        let output = URL(fileURLWithPath: CommandLine.arguments[1])
        let checks = try delegate.verifyGraphite(output)
        let receipt: [String: Any] = ["scope": "real AppKit views, synthetic data only", "checks": checks, "passed": checks.allSatisfy { $0["passed"] as? Bool == true }]
        let data = try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: output.appendingPathComponent("native-qa.json"))
        FileHandle.standardOutput.write(data)
        if !(receipt["passed"] as! Bool) { exit(1) }
    }
}
'''

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', help='Keep synthetic screenshots and QA JSON in this directory.')
    args = parser.parse_args()
    if sys.platform != 'darwin':
        raise SystemExit('macOS with an active WindowServer is required')
    OUT = Path(args.output).expanduser().resolve() if args.output else None
    with tempfile.TemporaryDirectory(prefix='clash-graphite-review-', dir='/private/tmp') as temporary:
        work = Path(temporary)
        if OUT is None:
            OUT = work / 'renders'
        OUT.mkdir(parents=True, exist_ok=True)
        sources = ['MultiMain.swift', 'ProfileRegistry.swift', 'MultiBatchRunner.swift', 'VerifiedMeasurement.swift', 'CompositeScore.swift', 'TestSchedule.swift', 'SwitchController.swift', 'AssistedSwitch.swift', 'TelemetryHistory.swift']
        for name in sources:
            shutil.copyfile(PROJECT / 'Sources' / name, work / name)
        main = work / 'MultiMain.swift'
        text = main.read_text()
        anchor = 'static var reducesMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }'
        assert text.count(anchor) == 1
        root_anchor = 'private let root = ProfileRegistry.defaultRoot'
        assert text.count(root_anchor) == 1
        patched = text.replace(anchor, 'static var reducesMotion: Bool { FixtureMotion.reduced }')
        patched = patched.replace(root_anchor, f'private let root = URL(fileURLWithPath: {json.dumps(str(work / "switch-fixture-root"))})')
        main.write_text(patched + DRIVER)
        home = work / 'home'
        home.mkdir(mode=0o700, exist_ok=True)
        env = os.environ.copy()
        cache = os.environ.get('CLASH_GRAPHITE_REVIEW_CACHE', str(work / 'cache'))
        env.update(HOME=str(home), CFFIXED_USER_HOME=str(home), CLANG_MODULE_CACHE_PATH=cache, SWIFT_MODULECACHE_PATH=cache)
        result = subprocess.run(['/usr/bin/swiftc', '-swift-version', '5', '-target', 'arm64-apple-macos12.0', '-D', 'MULTI_UI_TEST', '-parse-as-library', '-framework', 'AppKit', *[str(work / name) for name in sources], '-o', str(work / 'GraphiteReview')], env=env, capture_output=True, text=True, timeout=180)
        if result.returncode:
            print(result.stderr)
            return result.returncode
        result = subprocess.run([str(work / 'GraphiteReview'), str(OUT)], env=env, capture_output=True, text=True, timeout=45)
        (OUT / 'native-render.log').write_text(result.stderr)
        print(result.stdout)
        return result.returncode


if __name__ == '__main__':
    raise SystemExit(main())
