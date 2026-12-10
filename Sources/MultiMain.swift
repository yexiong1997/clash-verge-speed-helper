import AppKit
import Foundation
import Darwin

// This executable is separate from main.swift. It never writes profile files;
// an explicitly requested cross-profile change goes through the runtime
// injector, while controller selection remains opt-in and guarded.

enum MultiProfileRejectReason: String, Equatable {
    case proxyProviders = "proxy_providers"
    case noProxies = "no_proxies"
    case tooManyNodes = "too_many_nodes"
    case duplicateNode = "duplicate_node"
    case invalidNodeName = "invalid_node_name"
    case yamlAlias = "yaml_alias"
    case yamlTag = "yaml_tag"
    case duplicateKey = "duplicate_key"
    case nonStringKey = "non_string_key"
    case multiDocument = "multi_document"
    case yamlSyntax = "yaml_syntax"
    case invalidRoot = "invalid_root"

    var userDescription: String {
        switch self {
        case .proxyProviders: return "包含不支持的 proxy-providers（仅支持直接内联 proxies 列表）"
        case .noProxies: return "缺少有效的内联 proxies 节点列表"
        case .tooManyNodes: return "单订阅节点数超过安全上限（2000 个）"
        case .duplicateNode: return "订阅内存在重名节点"
        case .invalidNodeName: return "存在空节点名、超长节点名或非法控制字符"
        case .yamlAlias: return "包含不支持的 YAML 锚点或别名（& / *）"
        case .yamlTag: return "包含不支持的 YAML 显式标签（!!）"
        case .duplicateKey: return "YAML 存在重复键名"
        case .nonStringKey: return "YAML 存在非字符串键名"
        case .multiDocument: return "包含多个 YAML 文档（---）"
        case .yamlSyntax: return "YAML 语法或 UTF-8 编码异常"
        case .invalidRoot: return "配置根节点不是标准 YAML 映射"
        }
    }
}

enum MultiUIError: Error {
    case invalidProfile, staleProfile, budget, unavailable
    case invalidProfileReason(MultiProfileRejectReason)
    case profileRejected(profileName: String, reason: MultiProfileRejectReason)

    var previewFailureMessage: String {
        switch self {
        case let .profileRejected(profileName, reason):
            let clean = profileName.isEmpty ? "所选订阅" : "「\(profileName)」"
            return "\(clean)\(reason.userDescription)；可取消勾选该订阅或刷新重试"
        case let .invalidProfileReason(reason):
            return "\(reason.userDescription)；可取消勾选异常订阅或刷新重试"
        case .budget:
            return "所选订阅文件体积或总节点数超出安全上限（单文件 ≤ 1 MiB / 总节点 ≤ 2000）；请减少勾选订阅"
        case .staleProfile:
            return "本地订阅文件刚发生变化或快照已过期；请点击「刷新订阅列表」后重试"
        case .invalidProfile, .unavailable:
            return "当前已选订阅格式不兼容或无有效节点；可取消勾选异常订阅或刷新重试"
        }
    }
}

private let multiMaxProfileBytes = 1 * 1024 * 1024
private let multiMaxSnapshotBytes = 8 * 1024 * 1024
// MultiBatchJob makes a private copy for EVERY node, so budget the products,
// not merely the sum of unique snapshots.
private let multiMaxJobBytes = 64 * 1024 * 1024
private let multiMaxProfiles = 32
private let multiMaxNodes = 2000
private let multiMaxNameBytes = 1024

struct MultiFileVersion: Equatable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let mtimeSeconds: Int
    let mtimeNanos: Int
    let ctimeSeconds: Int
    let ctimeNanos: Int
    init(_ s: stat) {
        device = s.st_dev; inode = s.st_ino; size = s.st_size
        mtimeSeconds = s.st_mtimespec.tv_sec; mtimeNanos = s.st_mtimespec.tv_nsec
        ctimeSeconds = s.st_ctimespec.tv_sec; ctimeNanos = s.st_ctimespec.tv_nsec
    }
}

struct MultiProfileSnapshot {
    let option: ProfileOption
    let data: Data
    let version: MultiFileVersion
    let names: [String]
    let nodeTypes: [String: String]
    let endpointHashes: [String: String]

    init(option: ProfileOption, data: Data, version: MultiFileVersion, names: [String],
         nodeTypes: [String: String] = [:], endpointHashes: [String: String] = [:]) {
        self.option = option
        self.data = data
        self.version = version
        self.names = names
        self.nodeTypes = nodeTypes
        self.endpointHashes = endpointHashes
    }
}

struct MultiPreparedBatch {
    let registry: [ProfileOption]
    // Private byte-exact registry snapshot validated while preparing this batch.
    let registryData: Data
    let registryVersion: MultiFileVersion
    let profiles: [MultiProfileSnapshot]
    let options: MultiBatchOptions
    let parallel: Int
    let jobCount: Int
    let requestedBytes: Int
    // Preview snapshots are for the picker only and must never launch workers.
    let previewOnly: Bool
}

struct MultiIdentity: Hashable {
    let profile: Data
    let node: Data
    init(profile: Data, node: Data) {
        self.profile = profile
        self.node = node
    }
    init(profile: Data, node: String) {
        self.profile = profile
        self.node = Data(node.utf8)
    }
}

private func multiRequireContinuing(_ mayContinue: () -> Bool) throws {
    guard mayContinue() else { throw MultiUIError.unavailable }
}

// Open every directory component without following links.
private func multiRootDirectory(_ root: URL, mayContinue: () -> Bool = { true }) throws -> Int32 {
    try multiRequireContinuing(mayContinue)
    guard root.isFileURL, root.host == nil || root.host == "", root.query == nil,
          root.fragment == nil else { throw MultiUIError.unavailable }
    // Keep the caller's path spelling: Foundation's standardizedFileURL can
    // rewrite an existing /private/tmp prefix to the symlink /tmp. Following
    // that rewritten prefix would defeat the component-by-component no-follow
    // check (and incorrectly reject an otherwise safe synthetic root).
    let path = root.path
    guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw MultiUIError.unavailable }
    var fd = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw MultiUIError.unavailable }
    for component in path.split(separator: "/").map(String.init) {
        guard mayContinue() else { close(fd); throw MultiUIError.unavailable }
        guard component != ".", component != "..", !component.utf8.contains(0) else {
            close(fd); throw MultiUIError.unavailable
        }
        let next = component.withCString { openat(fd, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        close(fd)
        guard next >= 0 else { throw MultiUIError.unavailable }
        fd = next
    }
    guard mayContinue() else { close(fd); throw MultiUIError.unavailable }
    return fd
}

private func multiProfilesDirectory(_ root: URL, mayContinue: () -> Bool = { true }) throws -> Int32 {
    let rootFD = try multiRootDirectory(root, mayContinue: mayContinue)
    defer { close(rootFD) }
    try multiRequireContinuing(mayContinue)
    let fd = openat(rootFD, "profiles", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw MultiUIError.unavailable }
    return fd
}

private func multiIsRegular(_ s: stat) -> Bool {
    (s.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
}

// Recheck the exact registry bytes without spawning Ruby on the UI thread. The
// full parser validates this same version during preparation and postflight.
private func multiReadRegistrySnapshot(root: URL, mayContinue: () -> Bool = { true }) throws -> (Data, MultiFileVersion) {
    let directory = try multiRootDirectory(root, mayContinue: mayContinue)
    defer { close(directory) }
    try multiRequireContinuing(mayContinue)
    let filename = "profiles.yaml"
    let maximumBytes = 4 * 1024 * 1024
    var before = stat()
    guard fstatat(directory, filename, &before, AT_SYMLINK_NOFOLLOW) == 0,
          multiIsRegular(before), before.st_size > 0, before.st_size <= off_t(maximumBytes)
    else { throw MultiUIError.staleProfile }
    try multiRequireContinuing(mayContinue)
    let fd = openat(directory, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw MultiUIError.staleProfile }
    defer { close(fd) }
    var opened = stat()
    guard fstat(fd, &opened) == 0, multiIsRegular(opened),
          MultiFileVersion(before) == MultiFileVersion(opened) else { throw MultiUIError.staleProfile }
    var data = Data(), buffer = [UInt8](repeating: 0, count: 16_384)
    while true {
        try multiRequireContinuing(mayContinue)
        let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        if n == 0 { break }
        if n < 0 {
            if errno == EINTR { continue }
            throw MultiUIError.unavailable
        }
        guard data.count + n <= maximumBytes else { throw MultiUIError.budget }
        data.append(contentsOf: buffer[0..<n])
    }
    try multiRequireContinuing(mayContinue)
    var after = stat(), pathAfter = stat()
    guard !data.isEmpty, fstat(fd, &after) == 0, multiIsRegular(after),
          fstatat(directory, filename, &pathAfter, AT_SYMLINK_NOFOLLOW) == 0,
          multiIsRegular(pathAfter), MultiFileVersion(opened) == MultiFileVersion(after),
          MultiFileVersion(after) == MultiFileVersion(pathAfter), data.count == Int(after.st_size)
    else { throw MultiUIError.staleProfile }
    return (data, MultiFileVersion(after))
}

private func multiReadSnapshot(root: URL, option: ProfileOption, mayContinue: () -> Bool = { true }) throws -> (Data, MultiFileVersion) {
    let dir = try multiProfilesDirectory(root, mayContinue: mayContinue)
    defer { close(dir) }
    try multiRequireContinuing(mayContinue)
    let filename = (option.path as NSString).lastPathComponent
    let expectedPath = root.standardizedFileURL.appendingPathComponent("profiles", isDirectory: true)
        .appendingPathComponent(filename).path
    guard !filename.isEmpty, filename != ".", filename != "..",
          !filename.utf8.contains(47), !filename.utf8.contains(92), !filename.utf8.contains(0),
          expectedPath.utf8.elementsEqual(option.path.utf8) else { throw MultiUIError.staleProfile }
    var before = stat()
    guard filename.withCString({ fstatat(dir, $0, &before, AT_SYMLINK_NOFOLLOW) }) == 0,
          multiIsRegular(before), before.st_size > 0, before.st_size <= off_t(multiMaxProfileBytes)
    else { throw MultiUIError.invalidProfile }
    try multiRequireContinuing(mayContinue)
    let fd = filename.withCString { openat(dir, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
    guard fd >= 0 else { throw MultiUIError.staleProfile }
    defer { close(fd) }
    var opened = stat()
    guard fstat(fd, &opened) == 0, multiIsRegular(opened),
          MultiFileVersion(before) == MultiFileVersion(opened) else { throw MultiUIError.staleProfile }
    var data = Data(), buffer = [UInt8](repeating: 0, count: 16_384)
    while true {
        try multiRequireContinuing(mayContinue)
        let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        if n == 0 { break }
        if n < 0 {
            if errno == EINTR { continue }
            throw MultiUIError.unavailable
        }
        guard data.count + n <= multiMaxProfileBytes else { throw MultiUIError.budget }
        data.append(contentsOf: buffer[0..<n])
    }
    try multiRequireContinuing(mayContinue)
    var after = stat(), pathAfter = stat()
    guard !data.isEmpty, fstat(fd, &after) == 0, multiIsRegular(after),
          filename.withCString({ fstatat(dir, $0, &pathAfter, AT_SYMLINK_NOFOLLOW) }) == 0,
          multiIsRegular(pathAfter), MultiFileVersion(opened) == MultiFileVersion(after),
          MultiFileVersion(after) == MultiFileVersion(pathAfter), data.count == Int(after.st_size)
    else { throw MultiUIError.staleProfile }
    return (data, MultiFileVersion(after))
}

// Tolerate an explicit current-profile change, but reject replacement of the
// target profile file even when its bytes are identical.
func multiProfileSnapshotMatches(root: URL, profile: MultiProfileSnapshot) -> Bool {
    guard let (data, version) = try? multiReadSnapshot(root: root, option: profile.option) else { return false }
    return version == profile.version && data == profile.data
}

// Constant code is the only Ruby argv data. Config bytes are stdin only;
// stderr is discarded and stdout contains only validated node names (or a fixed
// ASCII reject code on exit 2). Aliases, duplicate mapping keys and
// proxy-providers are rejected rather than expanded; rule-providers is allowed
// because the verified worker only reads inline proxies and never fetches rules.
private let multiProfileInspector = #"""
require 'yaml'
require 'json'
require 'digest'
class Reject < StandardError; end
begin
  text = STDIN.read.force_encoding(Encoding::UTF_8)
  raise Reject, 'yaml_syntax' unless text.valid_encoding? && !text.empty?
  begin
    stream = Psych.parse_stream(text)
  rescue Psych::SyntaxError
    # YAML 1.2 (Go yaml.v3 / Mihomo) allows unquoted flow-mapping scalars with
    # non-spaced colons such as SS2022 base64:base64 passwords or IPv6 literals,
    # while libyaml/Psych (YAML 1.1) rejects them. Quote only those plain values
    # on fallback, then enforce the exact same strict AST/tag/alias/key checks.
    normalized = text.gsub(/(?<=:\s)([^\s,{}\[\]"'#&*!]+:[^\s,{}\[\]"'#&*!]+)(?=\s*[,}])/) do |m|
      '"' + m.gsub('\\', '\\\\').gsub('"', '\\"') + '"'
    end
    raise Reject, 'yaml_syntax' if normalized == text
    text = normalized
    stream = Psych.parse_stream(text)
  end
  raise Reject, 'yaml_syntax' if !stream || stream.children.empty?
  raise Reject, 'multi_document' if stream.children.length > 1
  stack = [stream]
  until stack.empty?
    node = stack.pop
    raise Reject, 'yaml_alias' if node.is_a?(Psych::Nodes::Alias)
    # Explicit tags could turn distinct source spellings into an identical key
    # after loading (for example, binary-encoded strings). Fail closed.
    raise Reject, 'yaml_tag' if node.respond_to?(:tag) && node.tag
    if node.is_a?(Psych::Nodes::Mapping)
      seen = {}
      node.children.each_slice(2) do |key, value|
        raise Reject, 'non_string_key' unless value && key.is_a?(Psych::Nodes::Scalar)
        raw = key.value.b
        raise Reject, 'duplicate_key' if seen.key?(raw)
        seen[raw] = true
      end
    end
    stack.concat(node.children) if node.respond_to?(:children) && node.children
  end
  data = YAML.safe_load(text, [], [], false)
  raise Reject, 'invalid_root' unless data.is_a?(Hash)
  # Implicit non-string keys can also collapse on load (e.g. 1 and 01).
  # Profile mappings are required to use unambiguous string keys throughout.
  stack = [data]
  until stack.empty?
    value = stack.pop
    if value.is_a?(Hash)
      raise Reject, 'non_string_key' unless value.keys.all? { |key| key.is_a?(String) }
      stack.concat(value.values)
    elsif value.is_a?(Array)
      stack.concat(value)
    end
  end
  raise Reject, 'proxy_providers' if data.key?('proxy-providers')
  proxies = data['proxies']
  raise Reject, 'no_proxies' unless proxies.is_a?(Array) && !proxies.empty?
  raise Reject, 'too_many_nodes' unless proxies.length <= 2000
  seen = {}
  names = []
  types = []
  endpoints = []
  proxies.each do |proxy|
    raise Reject, 'invalid_node_name' unless proxy.is_a?(Hash) && proxy['name'].is_a?(String)
    name = proxy['name']
    raise Reject, 'invalid_node_name' unless name.valid_encoding? && name.bytesize.between?(1, 1024)
    raise Reject, 'invalid_node_name' if name.match?(/[[:cntrl:]]/)
    raise Reject, 'duplicate_node' if seen.key?(name.b)
    seen[name.b] = true
    names << name
    raw_type = proxy['type']
    clean_type = (raw_type.is_a?(String) && raw_type.valid_encoding? && raw_type.bytesize <= 32 && !raw_type.match?(/[[:cntrl:]]/)) ? raw_type.strip : ''
    types << clean_type
    srv = proxy['server']
    has_port = !proxy['port'].nil? || !proxy['ports'].nil? || !proxy['port-range'].nil?
    if srv.is_a?(String) && !srv.strip.empty? && has_port
      ws_path = (proxy['ws-opts'].is_a?(Hash) && proxy['ws-opts']['path'].is_a?(String)) ? proxy['ws-opts']['path'] : ''
      grpc_svc = (proxy['grpc-opts'].is_a?(Hash) && proxy['grpc-opts']['grpc-service-name'].is_a?(String)) ? proxy['grpc-opts']['grpc-service-name'] : ''
      sni = proxy['servername'].is_a?(String) ? proxy['servername'] : (proxy['sni'].is_a?(String) ? proxy['sni'] : '')
      net = proxy['network'].is_a?(String) ? proxy['network'].downcase : ''
      tuple = [clean_type.downcase, srv.strip.downcase, proxy['port'].to_s, proxy['ports'].to_s, proxy['port-range'].to_s, net, sni.downcase, ws_path, grpc_svc]
      endpoints << Digest::SHA256.hexdigest(JSON.generate(tuple))[0, 16]
    else
      endpoints << ''
    end
  end
  STDOUT.write(JSON.generate({'names' => names, 'types' => types, 'endpoints' => endpoints}))
rescue Reject => e
  STDOUT.write(JSON.generate({'error' => e.message}))
  exit 2
rescue Psych::SyntaxError
  STDOUT.write(JSON.generate({'error' => 'yaml_syntax'}))
  exit 2
rescue Exception
  exit 1
end
"""#

private struct MultiNodeList: Decodable {
    let names: [String]
    let types: [String]?
    let endpoints: [String]?
}

private struct MultiNodeErrorPayload: Decodable {
    let error: String
}

func multiInspectProfileMetadata(_ data: Data) throws -> (names: [String], types: [String: String], endpointHashes: [String: String]) {
    guard !data.isEmpty, data.count <= multiMaxProfileBytes else { throw MultiUIError.budget }
    let process = Process(), input = Pipe(), output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ruby")
    process.arguments = ["--disable-gems", "-e", multiProfileInspector]
    process.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8"]
    process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
    guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1
    else { throw MultiUIError.unavailable }
    do { try process.run() } catch { throw MultiUIError.unavailable }
    try? input.fileHandleForReading.close(); try? output.fileHandleForWriting.close()
    let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10, execute: watchdog)
    var inputOK = true, outputOK = true, collected = Data()
    do { try input.fileHandleForWriting.write(contentsOf: data) } catch { inputOK = false }
    do { try input.fileHandleForWriting.close() } catch { inputOK = false }
    do {
        while let chunk = try output.fileHandleForReading.read(upToCount: 16_384), !chunk.isEmpty {
            if outputOK && collected.count + chunk.count <= 4 * 1024 * 1024 { collected.append(chunk) }
            else { outputOK = false } // Drain even on overflow; never retain raw output.
        }
    } catch { outputOK = false }
    try? output.fileHandleForReading.close()
    process.waitUntilExit(); watchdog.cancel()
    guard inputOK, outputOK, process.terminationReason == .exit else { throw MultiUIError.invalidProfile }
    if process.terminationStatus == 2,
       let payload = try? JSONDecoder().decode(MultiNodeErrorPayload.self, from: collected),
       let reason = MultiProfileRejectReason(rawValue: payload.error) {
        throw MultiUIError.invalidProfileReason(reason)
    }
    guard process.terminationStatus == 0,
          let parsed = try? JSONDecoder().decode(MultiNodeList.self, from: collected),
          !parsed.names.isEmpty, parsed.names.count <= multiMaxNodes else { throw MultiUIError.invalidProfile }
    var seen = Set<Data>()
    var typeMap: [String: String] = [:]
    var endpointMap: [String: String] = [:]
    let rawTypes = parsed.types ?? []
    let rawEndpoints = parsed.endpoints ?? []
    for (idx, name) in parsed.names.enumerated() {
        guard !name.isEmpty, name.utf8.count <= multiMaxNameBytes,
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              name.rangeOfCharacter(from: .newlines) == nil,
              seen.insert(Data(name.utf8)).inserted else { throw MultiUIError.invalidProfile }
        if idx < rawTypes.count && !rawTypes[idx].isEmpty {
            typeMap[name] = rawTypes[idx]
        }
        if idx < rawEndpoints.count && rawEndpoints[idx].count == 16 {
            endpointMap[name] = rawEndpoints[idx]
        }
    }
    return (parsed.names, typeMap, endpointMap)
}

func multiInspectNodesAndTypes(_ data: Data) throws -> ([String], [String: String]) {
    let meta = try multiInspectProfileMetadata(data)
    return (meta.names, meta.types)
}

func multiInspectNodes(_ data: Data) throws -> [String] {
    try multiInspectProfileMetadata(data).names
}

// Called only on a background queue. A refresh is a registry snapshot, not an
// authorization to follow the saved path; selected entries and content are
// checked before and after inspection and again after consent, before execution.
func multiPrepare(root: URL, registry: [ProfileOption], selected: Set<Data>,
                  options: MultiBatchOptions, parallel: Int,
                  nodeSelection: Set<MultiIdentity>? = nil, previewOnly: Bool = false) throws -> MultiPreparedBatch {
    let (registryData, registryVersion) = try multiReadRegistrySnapshot(root: root)
    guard !selected.isEmpty, selected.count <= multiMaxProfiles, (1...10).contains(parallel),
          options.downloadBytes > 0, options.streams == 2 || options.streams == 4,
          nodeSelection.map({ !$0.isEmpty }) ?? true,
          try ProfileRegistry.options(root: root) == registry else { throw MultiUIError.staleProfile }
    let chosen = registry.filter { selected.contains($0.id) }
    guard chosen.count == selected.count else { throw MultiUIError.staleProfile }
    var snapshots: [MultiProfileSnapshot] = [], uniqueBytes = 0, copiedBytes = 0, count = 0, totalNodes = 0
    var matched = Set<MultiIdentity>()
    for option in chosen {
        let (data, version) = try multiReadSnapshot(root: root, option: option)
        uniqueBytes += data.count
        guard uniqueBytes <= multiMaxSnapshotBytes else { throw MultiUIError.budget }
        let allNames: [String]
        let allTypes: [String: String]
        let allEndpoints: [String: String]
        do {
            (allNames, allTypes, allEndpoints) = try multiInspectProfileMetadata(data)
        } catch let MultiUIError.invalidProfileReason(reason) {
            throw MultiUIError.profileRejected(profileName: option.name, reason: reason)
        }
        totalNodes += allNames.count
        guard totalNodes <= multiMaxNodes else { throw MultiUIError.budget }
        let names = allNames.filter { name in
            let identity = MultiIdentity(profile: option.id, node: name)
            guard nodeSelection == nil || nodeSelection!.contains(identity) else { return false }
            matched.insert(identity)
            return true
        }
        count += names.count
        // A preview does not create jobs or per-node YAML copies. Actual runs
        // retain the original bound, calculated only for selected nodes.
        if !previewOnly && !names.isEmpty {
            guard data.count <= (multiMaxJobBytes - copiedBytes) / names.count else { throw MultiUIError.budget }
            copiedBytes += data.count * names.count
        }
        snapshots.append(MultiProfileSnapshot(option: option, data: data, version: version, names: names,
                                              nodeTypes: allTypes, endpointHashes: allEndpoints))
    }
    guard count > 0, nodeSelection == nil || matched == nodeSelection!,
          try ProfileRegistry.options(root: root) == registry,
          options.downloadBytes <= Int.max / count else { throw MultiUIError.staleProfile }
    let prepared = MultiPreparedBatch(registry: registry, registryData: registryData,
                                      registryVersion: registryVersion, profiles: snapshots,
                                      options: options, parallel: parallel, jobCount: count,
                                      requestedBytes: options.downloadBytes * count, previewOnly: previewOnly)
    try multiRevalidate(root: root, batch: prepared)
    return prepared
}

// This bounded, byte-exact check avoids a synchronous Ruby subprocess for
// every queued job. It still cannot be atomic with another process or spawn.
func multiQuickRevalidate(root: URL, batch: MultiPreparedBatch, mayContinue: () -> Bool = { true }) throws {
    let (before, beforeVersion) = try multiReadRegistrySnapshot(root: root, mayContinue: mayContinue)
    guard beforeVersion == batch.registryVersion, before == batch.registryData
    else { throw MultiUIError.staleProfile }
    for profile in batch.profiles {
        try multiRequireContinuing(mayContinue)
        let (data, version) = try multiReadSnapshot(root: root, option: profile.option, mayContinue: mayContinue)
        guard version == profile.version, data == profile.data else { throw MultiUIError.staleProfile }
    }
    try multiRequireContinuing(mayContinue)
    let (after, afterVersion) = try multiReadRegistrySnapshot(root: root, mayContinue: mayContinue)
    guard afterVersion == batch.registryVersion, after == batch.registryData
    else { throw MultiUIError.staleProfile }
    try multiRequireContinuing(mayContinue)
}

func multiRevalidate(root: URL, batch: MultiPreparedBatch) throws {
    guard try ProfileRegistry.options(root: root) == batch.registry else { throw MultiUIError.staleProfile }
    try multiQuickRevalidate(root: root, batch: batch)
    guard try ProfileRegistry.options(root: root) == batch.registry else { throw MultiUIError.staleProfile }
}

private func multiSameSnapshots(_ a: MultiPreparedBatch, _ b: MultiPreparedBatch) -> Bool {
    guard a.registry == b.registry, a.registryData == b.registryData,
          a.registryVersion == b.registryVersion, a.profiles.count == b.profiles.count else { return false }
    return zip(a.profiles, b.profiles).allSatisfy { left, right in
        left.option == right.option && left.version == right.version && left.data == right.data
    }
}

private func multiBatchIncludesCurrent(_ batch: MultiPreparedBatch) -> Bool {
    guard let active = batch.registry.first(where: { $0.isCurrent }) else { return false }
    return batch.profiles.contains(where: { $0.option.id == active.id && !$0.names.isEmpty })
}

func multiJobs(_ batch: MultiPreparedBatch) -> [MultiBatchJob] {
    guard !batch.previewOnly else { return [] }
    var jobs: [MultiBatchJob] = []
    jobs.reserveCapacity(batch.jobCount)
    for profile in batch.profiles {
        for name in profile.names {
            jobs.append(MultiBatchJob(profileIdentity: profile.option.id, nodeName: name,
                                      yamlSnapshot: profile.data, index: jobs.count, options: batch.options))
        }
    }
    return jobs
}

let multiFunnelMaxPromoted = 6
let multiFunnelStage0Threshold = 18
let multiFunnelStage0MaxPromoted = 18

enum MultiSpeedPreset: Int, CaseIterable {
    case eco = 0      // 省流：3s 稳态，前 8 名
    case balanced = 1 // 均衡（推荐）：4s 稳态，前 12 名 + 前 3 独占确认
    case accurate = 2 // 精准：5s 稳态，前 12 名逐个独占

    var shortTitle: String {
        switch self {
        case .eco: return "省流"
        case .balanced: return "均衡"
        case .accurate: return "精准"
        }
    }

    var stage1Limit: Int {
        switch self {
        case .eco: return 8
        case .balanced: return 12
        case .accurate: return 12
        }
    }

    var steadySeconds: Int {
        switch self {
        case .eco: return 3
        case .balanced: return 4
        case .accurate: return 5
        }
    }

    var downloadCapBytes: Int {
        switch self {
        case .eco: return 16 * 1_048_576
        case .balanced: return 32 * 1_048_576
        case .accurate: return 50 * 1_048_576
        }
    }

    var streams: Int {
        switch self {
        case .eco: return 2
        case .balanced, .accurate: return 4
        }
    }

    var parallel: Int {
        switch self {
        case .eco: return 3
        case .balanced: return 2
        case .accurate: return 1
        }
    }

    var confirmsTop3Exclusive: Bool {
        self == .balanced
    }

    func estimateSummary(candidateCount: Int) -> String {
        let testCount = max(1, min(candidateCount, stage1Limit))
        let estSeconds: Int
        let estMiB: Int
        switch self {
        case .eco:
            estSeconds = max(8, (candidateCount > stage1Limit ? 6 : 0) + Int(ceil(Double(testCount) / 3.0)) * 4)
            estMiB = testCount * 4
        case .balanced:
            estSeconds = max(15, (candidateCount > stage1Limit ? 8 : 0) + Int(ceil(Double(testCount) / 2.0)) * 5 + 12)
            estMiB = testCount * 8 + min(3, testCount) * 12
        case .accurate:
            estSeconds = max(18, (candidateCount > stage1Limit ? 8 : 0) + testCount * 6)
            estMiB = testCount * 14
        }
        return "预计 ~\(estMiB) MiB · 约 \(estSeconds) 秒"
    }
}

func multiIsFailureState(_ state: String) -> Bool {
    ["无效", "初筛无效", "已取消", "不可用", "秒扫不可用",
     "连不上", "测速站拒绝", "下载超时", "连接中断", "协议不支持", "下载失败"].contains(state)
}

func multiFriendlyProfileName(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.count >= 20,
          trimmed.unicodeScalars.allSatisfy({
              ($0.value >= 0x30 && $0.value <= 0x39) ||
              ($0.value >= 0x41 && $0.value <= 0x5A) ||
              ($0.value >= 0x61 && $0.value <= 0x7A) ||
              $0.value == 0x5F || $0.value == 0x2D
          }) else {
        return raw
    }
    return "订阅·\(trimmed.prefix(4))…\(trimmed.suffix(4))"
}

func multiRelativeAgeText(_ date: Date?, now: Date = Date()) -> String? {
    guard let date else { return nil }
    let sec = max(0, Int(now.timeIntervalSince(date)))
    if sec < 45 { return "刚刚" }
    if sec < 3600 { return "\(sec / 60) 分钟前" }
    return "\(sec / 3600) 小时前"
}

struct MultiDedupResult {
    static let empty = MultiDedupResult(
        representativeIDs: [],
        hiddenIDs: [],
        duplicateCountByID: [:],
        duplicateSourcesByID: [:],
        hiddenDuplicateCount: 0,
        siblingsByHash: [:]
    )
    let representativeIDs: Set<MultiIdentity>
    let hiddenIDs: Set<MultiIdentity>
    let duplicateCountByID: [MultiIdentity: Int]
    let duplicateSourcesByID: [MultiIdentity: [String]]
    let hiddenDuplicateCount: Int
    let siblingsByHash: [String: [MultiIdentity]]
}

func multiComputeEndpointDedup(rows: [MultiRow],
                               currentProfileID: Data?,
                               activeIdentity: MultiIdentity? = nil,
                               shortProfileName: ((Data, String) -> String)? = nil) -> MultiDedupResult {
    var groups: [String: [MultiRow]] = [:]
    var order: [String] = []
    var representativeIDs = Set<MultiIdentity>()
    var hiddenIDs = Set<MultiIdentity>()
    var duplicateCountByID: [MultiIdentity: Int] = [:]
    var duplicateSourcesByID: [MultiIdentity: [String]] = [:]
    var siblingsByHash: [String: [MultiIdentity]] = [:]

    for row in rows {
        guard let hash = row.endpointHash, !hash.isEmpty else {
            representativeIDs.insert(row.identity)
            continue
        }
        if groups[hash] == nil { order.append(hash) }
        groups[hash, default: []].append(row)
    }
    var hiddenCount = 0
    for hash in order {
        guard let members = groups[hash], !members.isEmpty else { continue }
        siblingsByHash[hash] = members.map(\.identity)
        if members.count == 1 {
            representativeIDs.insert(members[0].identity)
            continue
        }
        let chosen = members.min { a, b in
            let activeA = (activeIdentity != nil && a.identity == activeIdentity)
            let activeB = (activeIdentity != nil && b.identity == activeIdentity)
            if activeA != activeB { return activeA }
            let curA = (currentProfileID != nil && a.identity.profile == currentProfileID)
            let curB = (currentProfileID != nil && b.identity.profile == currentProfileID)
            if curA != curB { return curA }
            let candA = multiAutomaticNodeIsCandidate(a.nodeName)
            let candB = multiAutomaticNodeIsCandidate(b.nodeName)
            if candA != candB { return candA }
            let scoreA = a.eligibleScore ?? -1
            let scoreB = b.eligibleScore ?? -1
            if scoreA != scoreB { return scoreA > scoreB }
            return a.index < b.index
        }!
        representativeIDs.insert(chosen.identity)
        duplicateCountByID[chosen.identity] = members.count
        var seenSources = Set<String>()
        var sources: [String] = []
        for m in members {
            let label = shortProfileName?(m.identity.profile, m.profileName) ?? m.profileName
            if seenSources.insert(label).inserted {
                sources.append(label)
            }
            if m.identity != chosen.identity {
                hiddenIDs.insert(m.identity)
                hiddenCount += 1
            }
        }
        duplicateSourcesByID[chosen.identity] = sources
    }
    return MultiDedupResult(
        representativeIDs: representativeIDs,
        hiddenIDs: hiddenIDs,
        duplicateCountByID: duplicateCountByID,
        duplicateSourcesByID: duplicateSourcesByID,
        hiddenDuplicateCount: hiddenCount,
        siblingsByHash: siblingsByHash
    )
}

struct MultiRow {
    let identity: MultiIdentity
    let profileName: String
    let nodeName: String
    let index: Int
    var measurement: VerifiedMeasurement?
    var state: String
    var stage1Score: Double? = nil
    var probeLatencyMs: Double? = nil
    var probeJitterMs: Double? = nil
    var probeHeadAttempts: Int? = nil
    var probeHeadSuccesses: Int? = nil
    var probeAlive: Bool? = nil
    var probeNodeType: String? = nil
    var initialNodeType: String? = nil
    var endpointHash: String? = nil
    var duplicateCount: Int = 1
    var duplicateSources: [String] = []
    var testedAt: Date? = nil
    var effectiveNodeType: String? {
        measurement?.nodeType ?? probeNodeType ?? initialNodeType
    }
    var region: TelemetryNodeRegion {
        telemetryClassifyNodeRegion(nodeName)
    }
    var eligibleScore: Double? {
        guard multiAutomaticNodeIsCandidate(nodeName),
              let score = measurement?.score, score.isFinite else { return nil }
        return score
    }
}

func multiDefaultNodeSelection(_ rows: [MultiRow], hiddenIdentities: Set<MultiIdentity> = []) -> Set<MultiIdentity> {
    let scoped = hiddenIdentities.isEmpty ? rows : rows.filter { !hiddenIdentities.contains($0.identity) }
    let candidates = scoped.filter { multiAutomaticNodeIsCandidate($0.nodeName) }
    let chosen = candidates.isEmpty ? scoped : candidates
    return Set(chosen.map(\.identity))
}

// Pasted TSV can be interpreted as spreadsheet formulas. Prefix dangerous
// cells and prevent cell text from injecting column or row delimiters.
func multiTSVSafeCell(_ value: String) -> String {
    let cell = value.replacingOccurrences(of: "\t", with: " ")
        .replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
    let prefix = cell.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
    guard let first = prefix.first, "=+-@".contains(first) else { return cell }
    return "'" + cell
}

func multiRank(_ rows: [MultiRow]) -> [MultiRow] {
    rows.sorted { a, b in
        switch (a.eligibleScore, b.eligibleScore) {
        case let (x?, y?): return x == y ? a.index < b.index : x > y
        case (_?, nil): return true
        case (nil, _?): return false
        case (nil, nil):
            switch (a.stage1Score, b.stage1Score) {
            case let (x?, y?): return x == y ? a.index < b.index : x > y
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil):
                let pa: Double? = (a.probeAlive == true && multiAutomaticNodeIsCandidate(a.nodeName)) ? a.probeLatencyMs : nil
                let pb: Double? = (b.probeAlive == true && multiAutomaticNodeIsCandidate(b.nodeName)) ? b.probeLatencyMs : nil
                switch (pa, pb) {
                case let (x?, y?): return x == y ? a.index < b.index : x < y
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil):
                    let deadA = (a.probeAlive == false)
                    let deadB = (b.probeAlive == false)
                    if deadA != deadB { return !deadA }
                    return a.index < b.index
                }
            }
        }
    }
}

// The visible catalogue and test jobs are separate: unchecked nodes remain
// available for manual selection, but never retain a previous run's score.
func multiPreviewRows(_ batch: MultiPreparedBatch) -> [MultiRow] {
    var rows: [MultiRow] = []
    for profile in batch.profiles {
        for name in profile.names {
            rows.append(MultiRow(identity: MultiIdentity(profile: profile.option.id, node: name),
                                 profileName: "\(profile.option.name) [\(profile.option.uid)]",
                                 nodeName: name, index: rows.count, measurement: nil, state: "待测速",
                                 initialNodeType: profile.nodeTypes[name],
                                 endpointHash: profile.endpointHashes[name]))
        }
    }
    return rows
}

func multiRunRows(_ rows: [MultiRow], jobs: [MultiBatchJob]) -> [MultiRow]? {
    let identities = jobs.map { MultiIdentity(profile: $0.profileIdentity, node: $0.nodeName) }
    let catalogue = Set(rows.map(\.identity)), selected = Set(identities)
    guard catalogue.count == rows.count, selected.count == identities.count,
          !selected.isEmpty, selected.isSubset(of: catalogue) else { return nil }
    return rows.map { original in
        var row = original
        row.measurement = nil
        row.stage1Score = nil
        if selected.contains(row.identity) {
            row.state = "等待"
        } else if original.state == "秒扫未晋级" || original.state == "秒扫不可用" {
            row.state = original.state
        } else {
            row.state = "未勾选"
        }
        return row
    }
}

func multiFunnelStage2Rows(_ rows: [MultiRow], jobs: [MultiBatchJob]) -> [MultiRow]? {
    let identities = jobs.map { MultiIdentity(profile: $0.profileIdentity, node: $0.nodeName) }
    let catalogue = Set(rows.map(\.identity)), selected = Set(identities)
    guard catalogue.count == rows.count, selected.count == identities.count,
          !selected.isEmpty, selected.isSubset(of: catalogue) else { return nil }
    return rows.map { original in
        var row = original
        row.measurement = nil
        if selected.contains(row.identity) {
            row.stage1Score = nil
            row.state = "等待"
        } else if let score = original.eligibleScore {
            row.stage1Score = score
            row.state = String(format: "初筛 %.1f分", score)
        } else {
            row.stage1Score = nil
            if original.measurement?.score != nil {
                row.state = "初筛信息项"
            } else if original.state == "无效" || original.measurement != nil {
                row.state = "初筛无效"
            } else if original.state == "已取消" {
                row.state = "已取消"
            } else {
                row.state = "未勾选"
            }
        }
        return row
    }
}

func multiPatrolRows(_ rows: [MultiRow], jobs: [MultiBatchJob]) -> [MultiRow]? {
    let identities = jobs.map { MultiIdentity(profile: $0.profileIdentity, node: $0.nodeName) }
    let catalogue = Set(rows.map(\.identity)), selected = Set(identities)
    guard catalogue.count == rows.count, selected.count == identities.count,
          !selected.isEmpty, selected.isSubset(of: catalogue) else { return nil }
    return rows.map { original in
        var row = original
        if selected.contains(row.identity) {
            row.measurement = nil
            row.stage1Score = nil
            row.state = "等待"
        }
        return row
    }
}

enum MultiWorkbenchViewMode: Int, Equatable {
    case live = 0
    case history = 1
}

enum MultiActiveRunKind: Equatable {
    case none
    case normal
    case patrol
}

func multiDisplayNodeName(_ raw: String) -> String {
    let twFlag = "\u{1F1F9}\u{1F1FC}"
    guard raw.contains(twFlag) else { return raw }
    let stripped = raw.replacingOccurrences(of: twFlag, with: "")
    let lower = stripped.lowercased()
    let hasTaiwanLabel = stripped.contains("台湾") || stripped.contains("台灣") || stripped.contains("台北") ||
        stripped.contains("台中") || stripped.contains("高雄") || lower.contains("taiwan") ||
        lower.range(of: #"(^|[^a-z0-9])tw([^a-z0-9]|$)"#, options: .regularExpression) != nil
    if hasTaiwanLabel {
        return stripped.replacingOccurrences(of: #" {2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
    return raw.replacingOccurrences(of: twFlag, with: "[TW]")
        .replacingOccurrences(of: #" {2,}"#, with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespaces)
}

func multiSearchTokens(_ query: String) -> [String] {
    query.split(whereSeparator: { $0.isWhitespace }).map(String.init).filter { !$0.isEmpty }
}

func multiMatchesSearchTokens(_ tokens: [String], fields: [String]) -> Bool {
    guard !tokens.isEmpty else { return true }
    return tokens.allSatisfy { token in
        fields.contains { !$0.isEmpty && $0.localizedCaseInsensitiveContains(token) }
    }
}

func multiVisibleHistoryIndices(
    _ summaries: [TelemetryNodeSummary],
    query: String,
    selectedProfiles: Set<Data>,
    selectedOnly: Bool,
    sortColumn: String? = nil,
    sortAscending: Bool = false,
    regionFilter: TelemetryNodeRegion? = nil
) -> [Int] {
    let tokens = multiSearchTokens(query)
    var indices = summaries.indices.filter { idx in
        let item = summaries[idx]
        if selectedOnly && !selectedProfiles.contains(item.identity.profile) {
            return false
        }
        let region = telemetryClassifyNodeRegion(item.nodeName)
        if let rf = regionFilter, region != rf {
            return false
        }
        guard multiMatchesSearchTokens(tokens, fields: [
            item.nodeName, item.profileName, item.profileUID, item.nodeType, region.chipTitle, region.rawValue
        ]) else {
            return false
        }
        return true
    }
    if let col = sortColumn {
        indices.sort { lhs, rhs in
            let a = summaries[lhs], b = summaries[rhs]
            let cmp: Bool?
            switch col {
            case "rank":
                cmp = lhs != rhs ? (sortAscending ? (lhs < rhs) : (lhs > rhs)) : nil
            case "profile":
                let ord = a.profileName.localizedStandardCompare(b.profileName)
                cmp = ord == .orderedSame ? nil : (sortAscending ? (ord == .orderedAscending) : (ord == .orderedDescending))
            case "node":
                let ord = a.nodeName.localizedStandardCompare(b.nodeName)
                cmp = ord == .orderedSame ? nil : (sortAscending ? (ord == .orderedAscending) : (ord == .orderedDescending))
            case "type":
                let ord = a.nodeType.localizedCaseInsensitiveCompare(b.nodeType)
                cmp = ord == .orderedSame ? nil : (sortAscending ? (ord == .orderedAscending) : (ord == .orderedDescending))
            case "speed":
                if a.weightedMedianSpeedBytesPerSecond != b.weightedMedianSpeedBytesPerSecond {
                    cmp = sortAscending ? (a.weightedMedianSpeedBytesPerSecond < b.weightedMedianSpeedBytesPerSecond) : (a.weightedMedianSpeedBytesPerSecond > b.weightedMedianSpeedBytesPerSecond)
                } else { cmp = nil }
            case "latency":
                let la = a.successCount > 0 ? a.weightedMedianLatencyMs : nil
                let lb = b.successCount > 0 ? b.weightedMedianLatencyMs : nil
                switch (la, lb) {
                case let (x?, y?) where x != y: cmp = sortAscending ? (x < y) : (x > y)
                case (_?, nil): cmp = true
                case (nil, _?): cmp = false
                default: cmp = nil
                }
            case "failure":
                if a.availabilityRate != b.availabilityRate {
                    cmp = sortAscending ? (a.availabilityRate < b.availabilityRate) : (a.availabilityRate > b.availabilityRate)
                } else { cmp = nil }
            case "jitter":
                if a.successCount != b.successCount {
                    cmp = sortAscending ? (a.successCount < b.successCount) : (a.successCount > b.successCount)
                } else if a.totalCount != b.totalCount {
                    cmp = sortAscending ? (a.totalCount < b.totalCount) : (a.totalCount > b.totalCount)
                } else { cmp = nil }
            case "score":
                if a.longTermScore != b.longTermScore {
                    cmp = sortAscending ? (a.longTermScore < b.longTermScore) : (a.longTermScore > b.longTermScore)
                } else { cmp = nil }
            default:
                cmp = nil
            }
            return cmp ?? (lhs < rhs)
        }
    }
    return indices
}

enum MultiRowStatusFilter: Int, Equatable {
    case all = 0
    case validOnly = 1
    case testingOnly = 2
    case failedOnly = 3
}

func multiVisibleRows(_ rows: [MultiRow], query: String,
                      statusFilter: MultiRowStatusFilter = .all,
                      activeIdentities: Set<MultiIdentity> = [],
                      sortColumn: String? = nil,
                      sortAscending: Bool = false,
                      regionFilter: TelemetryNodeRegion? = nil,
                      hiddenIdentities: Set<MultiIdentity> = []) -> [Int] {
    let tokens = multiSearchTokens(query)
    var indices = rows.indices.filter { idx in
        let item = rows[idx]
        if hiddenIdentities.contains(item.identity) { return false }
        if let rf = regionFilter, item.region != rf { return false }
        let matchesQuery = multiMatchesSearchTokens(tokens, fields: [
            item.nodeName, item.profileName, item.effectiveNodeType ?? "", item.region.chipTitle, item.region.rawValue
        ])
        guard matchesQuery else { return false }
        switch statusFilter {
        case .all:
            return true
        case .validOnly:
            return item.eligibleScore != nil || (item.measurement == nil && item.probeAlive == true)
        case .testingOnly:
            return activeIdentities.contains(item.identity) || item.state == "等待" || item.state == "探活中"
        case .failedOnly:
            return multiIsFailureState(item.state) ||
                (item.measurement != nil && item.eligibleScore == nil) ||
                (item.measurement == nil && item.probeAlive == false)
        }
    }
    if let col = sortColumn {
        indices.sort { lhs, rhs in
            let a = rows[lhs], b = rows[rhs]
            let cmp: Bool?
            switch col {
            case "speed":
                switch (a.measurement?.downloadBytesPerSecond, b.measurement?.downloadBytesPerSecond) {
                case let (x?, y?) where x != y: cmp = sortAscending ? (x < y) : (x > y)
                case (_?, nil): cmp = true
                case (nil, _?): cmp = false
                default: cmp = nil
                }
            case "latency":
                let la = a.measurement?.latencyMilliseconds ?? (a.probeAlive == true ? a.probeLatencyMs : nil)
                let lb = b.measurement?.latencyMilliseconds ?? (b.probeAlive == true ? b.probeLatencyMs : nil)
                switch (la, lb) {
                case let (x?, y?) where x != y: cmp = sortAscending ? (x < y) : (x > y)
                case (_?, nil): cmp = true
                case (nil, _?): cmp = false
                default: cmp = nil
                }
            case "failure":
                let fa = a.measurement.map { $0.headAttempts > 0 ? Double($0.headAttempts - $0.headSuccesses) / Double($0.headAttempts) : 1.0 }
                let fb = b.measurement.map { $0.headAttempts > 0 ? Double($0.headAttempts - $0.headSuccesses) / Double($0.headAttempts) : 1.0 }
                switch (fa, fb) {
                case let (x?, y?) where x != y: cmp = sortAscending ? (x < y) : (x > y)
                case (_?, nil): cmp = true
                case (nil, _?): cmp = false
                default: cmp = nil
                }
            case "jitter":
                let ja = a.measurement?.jitterMilliseconds ?? (a.probeAlive == true ? a.probeJitterMs : nil)
                let jb = b.measurement?.jitterMilliseconds ?? (b.probeAlive == true ? b.probeJitterMs : nil)
                switch (ja, jb) {
                case let (x?, y?) where x != y: cmp = sortAscending ? (x < y) : (x > y)
                case (_?, nil): cmp = true
                case (nil, _?): cmp = false
                default: cmp = nil
                }
            case "score":
                switch (a.eligibleScore, b.eligibleScore) {
                case let (x?, y?) where x != y: cmp = sortAscending ? (x < y) : (x > y)
                case (_?, nil): cmp = true
                case (nil, _?): cmp = false
                case (nil, nil):
                    switch (a.stage1Score, b.stage1Score) {
                    case let (x?, y?) where x != y: cmp = sortAscending ? (x < y) : (x > y)
                    case (_?, nil): cmp = true
                    case (nil, _?): cmp = false
                    default: cmp = nil
                    }
                default: cmp = nil
                }
            case "profile":
                let ord = a.profileName.localizedStandardCompare(b.profileName)
                cmp = ord == .orderedSame ? nil : (sortAscending ? (ord == .orderedAscending) : (ord == .orderedDescending))
            case "node":
                let ord = a.nodeName.localizedStandardCompare(b.nodeName)
                cmp = ord == .orderedSame ? nil : (sortAscending ? (ord == .orderedAscending) : (ord == .orderedDescending))
            case "type":
                let ta = a.effectiveNodeType
                let tb = b.effectiveNodeType
                switch (ta, tb) {
                case let (x?, y?):
                    let ord = x.localizedCaseInsensitiveCompare(y)
                    cmp = ord == .orderedSame ? nil : (sortAscending ? (ord == .orderedAscending) : (ord == .orderedDescending))
                case (_?, nil): cmp = true
                case (nil, _?): cmp = false
                default: cmp = nil
                }
            case "rank":
                if a.index != b.index { cmp = sortAscending ? (a.index < b.index) : (a.index > b.index) }
                else { cmp = nil }
            default:
                cmp = nil
            }
            return cmp ?? (a.index < b.index)
        }
    }
    return indices
}

func multiFunnelPromotedIdentities(rows: [MultiRow], runIdentities: Set<MultiIdentity>, topCount: Int) -> Set<MultiIdentity> {
    let limit = max(1, min(50, topCount))
    let ranked = multiRank(rows).filter { runIdentities.contains($0.identity) && $0.eligibleScore != nil }
    return Set(ranked.prefix(limit).map(\.identity))
}

// Require exactly one output string; the strict decoder itself rejects embedded
// newlines while permitting a single LF or CRLF line terminator. Never display
// a parser error or raw worker output.
func multiDecode(_ result: MultiBatchResult, job: MultiBatchJob) -> VerifiedMeasurement? {
    guard case .success(let lines) = result, lines.count == 1,
          lines[0].utf8.count <= 1_048_576,
          let measurement = VerifiedMeasurement.decode(Data(lines[0].utf8), expectedName: job.nodeName,
                  requestedBytes: job.options.downloadBytes, streams: job.options.streams),
          measurement.nodeName.utf8.elementsEqual(job.nodeName.utf8),
          !measurement.nodeType.isEmpty, measurement.nodeType.utf8.count <= 256,
          measurement.nodeType.rangeOfCharacter(from: .controlCharacters) == nil,
          measurement.headAttempts > 0, measurement.headSuccesses >= 0,
          measurement.headSuccesses <= measurement.headAttempts,
          measurement.downloadBytesPerSecond.isFinite, measurement.downloadBytesPerSecond >= 0,
          measurement.latencyMilliseconds.isFinite, measurement.latencyMilliseconds >= 0,
          measurement.jitterMilliseconds.isFinite, measurement.jitterMilliseconds >= 0,
          measurement.score.map({ $0.isFinite && (0...100).contains($0) }) ?? true
    else { return nil }
    return measurement
}

// String equality in Swift is canonically equivalent; all controller and profile
// identities here deliberately compare the actual UTF-8 bytes instead.
func multiBytesEqual(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

struct MultiControllerIdentity: Equatable {
    let path: String
    let device: dev_t
    let inode: ino_t
    static func == (a: Self, b: Self) -> Bool {
        multiBytesEqual(a.path, b.path) && a.device == b.device && a.inode == b.inode
    }
}

// Only unique, same-effective-user sockets are candidates; aliases for the same
// device/inode count once. The controller itself repeats the identity check.
func multiUniqueController(paths: [String]) -> MultiControllerIdentity? {
    var candidates: [MultiControllerIdentity] = []
    for path in paths {
        let bytes = Array(path.utf8), parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard bytes.first == 47, bytes.count > 1, bytes.count < 104,
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              parts.first == "", parts.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { continue }
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFSOCK),
              info.st_uid == geteuid() else { continue }
        let item = MultiControllerIdentity(path: path, device: info.st_dev, inode: info.st_ino)
        if !candidates.contains(where: { $0.device == item.device && $0.inode == item.inode }) { candidates.append(item) }
    }
    return candidates.count == 1 ? candidates[0] : nil
}

// A socket file can outlive the core that created it. Probe the local
// controller itself before selecting an identity so a stale generated config
// socket cannot make the live Verge service socket look ambiguous. This is a
// bounded, read-only request and stops after the HTTP headers are complete.
private func multiControllerResponds(path: String) -> Bool {
    let bytes = Array(path.utf8)
    var address = sockaddr_un()
    let pathCapacity = MemoryLayout.size(ofValue: address.sun_path)
    guard !bytes.isEmpty, bytes.count + 1 < pathCapacity else { return false }
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
        raw.initializeMemory(as: UInt8.self, repeating: 0)
        raw.copyBytes(from: bytes)
    }

    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var timeout = timeval(tv_sec: 1, tv_usec: 0)
    guard setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout,
                     socklen_t(MemoryLayout<timeval>.size)) == 0,
          setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                     socklen_t(MemoryLayout<timeval>.size)) == 0 else { return false }
    var noSignal: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal,
                   socklen_t(MemoryLayout<Int32>.size))
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else { return false }

    let request = Array("GET /proxies HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".utf8)
    var sent = 0
    while sent < request.count {
        let count = request.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return Darwin.send(fd, base.advanced(by: sent), request.count - sent, 0)
        }
        if count > 0 { sent += count; continue }
        if count < 0 && errno == EINTR { continue }
        return false
    }

    var response = Data()
    var buffer = [UInt8](repeating: 0, count: 16 * 1024)
    let separator = Data([13, 10, 13, 10])
    while response.count <= 256 * 1024 {
        let count = buffer.withUnsafeMutableBytes {
            Darwin.recv(fd, $0.baseAddress, $0.count, 0)
        }
        if count > 0 {
            response.append(contentsOf: buffer[0..<count])
            guard let end = response.range(of: separator) else { continue }
            let header = response[..<end.lowerBound]
            guard let text = String(data: header, encoding: .utf8),
                  let first = text.split(separator: "\r\n", omittingEmptySubsequences: false).first
            else { return false }
            let fields = first.split(separator: " ", omittingEmptySubsequences: true)
            return fields.count >= 2 && fields[1] == "200"
        }
        if count < 0 && errno == EINTR { continue }
        return false
    }
    return false
}

// Return the generated Unix socket only. The config is opened no-follow and
// bounded; Ruby sees the bytes on stdin, emits no other config, and has a
// watchdog. An unreadable/ambiguous config fails closed, rather than hiding a
// second controller candidate. Missing config permits the Verge service socket.
private func multiConfiguredSocket(root: URL) throws -> String? {
    let fd = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw MultiUIError.unavailable }
    defer { close(fd) }
    var before = stat()
    if fstatat(fd, "clash-verge.yaml", &before, AT_SYMLINK_NOFOLLOW) != 0 {
        if errno == ENOENT { return nil }
        throw MultiUIError.unavailable
    }
    guard multiIsRegular(before), before.st_size >= 0, before.st_size <= 4 * 1024 * 1024 else { throw MultiUIError.unavailable }
    let inputFD = openat(fd, "clash-verge.yaml", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard inputFD >= 0 else { throw MultiUIError.unavailable }
    defer { close(inputFD) }
    var opened = stat(), after = stat(), named = stat()
    guard fstat(inputFD, &opened) == 0, MultiFileVersion(before) == MultiFileVersion(opened) else { throw MultiUIError.unavailable }
    var data = Data(), buffer = [UInt8](repeating: 0, count: 16384)
    while true {
        let n = buffer.withUnsafeMutableBytes { Darwin.read(inputFD, $0.baseAddress, $0.count) }
        if n == 0 { break }
        if n < 0 { if errno == EINTR { continue }; throw MultiUIError.unavailable }
        guard data.count + n <= 4 * 1024 * 1024 else { throw MultiUIError.unavailable }
        data.append(contentsOf: buffer[0..<n])
    }
    guard fstat(inputFD, &after) == 0, fstatat(fd, "clash-verge.yaml", &named, AT_SYMLINK_NOFOLLOW) == 0,
          multiIsRegular(after), multiIsRegular(named), MultiFileVersion(opened) == MultiFileVersion(after),
          MultiFileVersion(after) == MultiFileVersion(named), data.count == Int(after.st_size) else { throw MultiUIError.unavailable }
    let script = #"""
require 'yaml'
require 'json'
begin
  stream = Psych.parse_stream(STDIN.read)
  raise unless stream.children.length == 1
  nodes = [stream]
  until nodes.empty?
    n = nodes.pop
    if n.is_a?(Psych::Nodes::Mapping)
      keys = {}
      n.children.each_slice(2) do |k,v|
        raise unless v && k.is_a?(Psych::Nodes::Scalar) && !keys[k.value.b]
        keys[k.value.b] = true
      end
    end
    nodes.concat(n.children) if n.respond_to?(:children) && n.children
  end
  value = YAML.safe_load(stream.to_yaml, [Symbol], [], false)
  raise unless value.is_a?(Hash)
  socket = value['external-controller-unix']
  raise unless socket.nil? || socket.is_a?(String)
  raise if socket && socket.bytesize > 8192
  STDOUT.write(JSON.generate({'socket'=>socket}))
rescue Exception
  exit 1
end
"""#
    let process = Process(), input = Pipe(), output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ruby")
    process.arguments = ["--disable-gems", "-e", script]
    process.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8"]
    process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
    guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw MultiUIError.unavailable }
    do { try process.run() } catch { throw MultiUIError.unavailable }
    try? input.fileHandleForReading.close(); try? output.fileHandleForWriting.close()
    let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10, execute: watchdog)
    var good = true, outputData = Data()
    do { try input.fileHandleForWriting.write(contentsOf: data); try input.fileHandleForWriting.close() }
    catch { good = false; try? input.fileHandleForWriting.close() }
    do {
        while let chunk = try output.fileHandleForReading.read(upToCount: 16384), !chunk.isEmpty {
            if outputData.count + chunk.count <= 32768 { outputData.append(chunk) } else { good = false }
        }
    } catch { good = false }
    try? output.fileHandleForReading.close(); process.waitUntilExit(); watchdog.cancel()
    guard good, process.terminationReason == .exit, process.terminationStatus == 0,
          let object = try? JSONSerialization.jsonObject(with: outputData) as? [String: Any] else { throw MultiUIError.unavailable }
    return object["socket"] as? String
}

func multiLocalController(root: URL) -> MultiControllerIdentity? {
    do {
        var paths = ["/var/run/clash-verge-service/users/\(geteuid())/verge-mihomo.sock"]
        if let configured = try multiConfiguredSocket(root: root) { paths.append(configured) }
        // The service path is deliberately first. A stale config socket may
        // still pass lstat(), so only a live read-only controller response can
        // make a path eligible; if both respond, keep the service identity.
        for path in paths {
            guard let identity = multiUniqueController(paths: [path]),
                  multiControllerResponds(path: identity.path) else { continue }
            return identity
        }
        return nil
    } catch { return nil }
}

// Clash Verge may create its service socket shortly after the window appears.
// A single discovery attempt turns that normal startup race into a persistent
// error in the footer. Keep the bounded retry off the main thread and return
// the first live, same-user controller identity; callers still fail closed
// when the controller never becomes available.
func multiWaitForLocalController(root: URL, attempts: Int = 12,
                                 delay: TimeInterval = 0.25) -> MultiControllerIdentity? {
    let boundedAttempts = max(1, min(attempts, 40))
    let boundedDelay = max(0, min(delay, 2))
    for index in 0..<boundedAttempts {
        if let identity = multiLocalController(root: root) { return identity }
        if index + 1 < boundedAttempts, boundedDelay > 0 {
            Thread.sleep(forTimeInterval: boundedDelay)
        }
    }
    return nil
}

// These helpers are pure so canonical-equivalent but byte-distinct names and
// all pre-test capture requirements can be exercised without a controller.
func multiGroupCandidates(_ groups: [ProxyGroup], testedNames: [String]) -> [ProxyGroup] {
    let names = Set(testedNames.map { Data($0.utf8) })
    guard !names.isEmpty else { return [] }
    var counts: [Data: Int] = [:]
    for group in groups { counts[Data(group.name.utf8), default: 0] += 1 }
    return groups.filter { group in
        let key = Data(group.name.utf8)
        return !group.name.isEmpty && !group.now.isEmpty && group.now.utf8.count <= 8192 &&
            !group.now.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) &&
            counts[key] == 1 && group.all.contains(where: { names.contains(Data($0.utf8)) })
    }
}

func multiSuggestedGroup(_ groups: [ProxyGroup], testedNames: [String]) -> String? {
    let names = Set(testedNames.map { Data($0.utf8) })
    guard !names.isEmpty else { return nil }
    let full = multiGroupCandidates(groups, testedNames: testedNames).filter { group in
        !multiBytesEqual(group.name, "GLOBAL") && names.isSubset(of: Set(group.all.map { Data($0.utf8) }))
    }
    return full.count == 1 ? full[0].name : nil
}

private func multiNormalizedGroupKey(_ name: String) -> String {
    var scalars = String.UnicodeScalarView()
    for scalar in name.unicodeScalars {
        if CharacterSet.alphanumerics.contains(scalar) {
            scalars.append(scalar)
        }
    }
    return String(scalars).lowercased()
}

private let multiPrimarySelectorKeys: Set<String> = [
    "proxy", "proxies", "select", "selector", "nodeselect", "proxyselect", "main", "default", "manual",
    "节点选择", "手动切换", "手动选择", "节点切换", "选择节点", "代理选择", "手动节点",
    "代理", "主节点", "主代理", "默认", "默认节点", "默认代理", "国外流量", "国外代理", "节点", "全局选择"
]

func multiSmartGroupIndex(candidates: [ProxyGroup], testedNames: [String]) -> Int? {
    let nonGlobal = candidates.indices.filter { !multiBytesEqual(candidates[$0].name, "GLOBAL") }
    guard !nonGlobal.isEmpty else { return nil }
    if nonGlobal.count == 1 { return nonGlobal[0] }
    let testedSet = Set(testedNames.map { Data($0.utf8) })
    guard !testedSet.isEmpty else { return nil }
    let overlapCounts: [Int: Int] = Dictionary(uniqueKeysWithValues: nonGlobal.map { idx in
        let members = Set(candidates[idx].all.map { Data($0.utf8) })
        return (idx, members.intersection(testedSet).count)
    })
    let fullCoverage = nonGlobal.filter { (overlapCounts[$0] ?? 0) == testedSet.count }
    if fullCoverage.count == 1 { return fullCoverage[0] }
    let namePool: [Int]
    if !fullCoverage.isEmpty {
        namePool = fullCoverage
    } else {
        let highCoverage = nonGlobal.filter { (overlapCounts[$0] ?? 0) * 5 >= testedSet.count * 4 }
        namePool = highCoverage.isEmpty ? nonGlobal : highCoverage
    }
    let primaryMatches = namePool.filter {
        multiPrimarySelectorKeys.contains(multiNormalizedGroupKey(candidates[$0].name))
    }
    if primaryMatches.count == 1 { return primaryMatches[0] }
    // Structural parent disambiguation for ACL4SSR/Subconverter configs where the
    // top-level primary selector (e.g. "🚀 节点选择") embeds a sub-selector ("✋ 手动切换"):
    // pick the unique primary match that references another primary match and is not referenced back.
    if primaryMatches.count > 1 {
        let primaryNames: [Int: Data] = Dictionary(uniqueKeysWithValues: primaryMatches.map { ($0, Data(candidates[$0].name.utf8)) })
        let primaryMembers: [Int: Set<Data>] = Dictionary(uniqueKeysWithValues: primaryMatches.map { ($0, Set(candidates[$0].all.map { Data($0.utf8) })) })
        let parents = primaryMatches.filter { idx in
            let myMembers = primaryMembers[idx] ?? []
            let myName = primaryNames[idx]!
            let refsOther = primaryMatches.contains { other in other != idx && myMembers.contains(primaryNames[other]!) }
            let refdByOther = primaryMatches.contains { other in other != idx && (primaryMembers[other]?.contains(myName) ?? false) }
            return refsOther && !refdByOther
        }
        if parents.count == 1 { return parents[0] }
    }
    if testedSet.count >= 2 {
        let dominant = nonGlobal.filter { (overlapCounts[$0] ?? 0) * 5 >= testedSet.count * 4 }
        if dominant.count == 1 {
            let winnerIdx = dominant[0]
            let othersLow = nonGlobal.allSatisfy { idx in
                idx == winnerIdx || (overlapCounts[idx] ?? 0) * 2 < testedSet.count
            }
            if othersLow { return winnerIdx }
        }
    }
    return nil
}

struct MultiSwitchCapture {
    let controller: MultiControllerIdentity
    let profile: MultiProfileSnapshot
    let groupName: String
    let now: String
}

enum MultiGroupRefreshChoice: Equatable {
    case select(Int)
    case noSelection
    case invalidateRecurringAuthorization
}

// A background refresh may update a group's `now`, but an armed recurring
// authorization must remain bound to the same controller, profile and group.
func multiGroupRefreshChoice(previous: MultiSwitchCapture?, recurring: MultiSwitchCapture?,
                             controller: MultiControllerIdentity, profile: MultiProfileSnapshot,
                             candidates: [ProxyGroup]) -> MultiGroupRefreshChoice {
    func index(_ capture: MultiSwitchCapture) -> Int? {
        guard capture.controller == controller, capture.profile.option.id == profile.option.id,
              multiBytesEqual(capture.profile.option.path, profile.option.path),
              capture.profile.data == profile.data, capture.profile.version == profile.version else { return nil }
        let matches = candidates.indices.filter { multiBytesEqual(candidates[$0].name, capture.groupName) }
        return matches.count == 1 ? matches[0] : nil
    }
    if let recurring = recurring {
        guard let match = index(recurring) else { return .invalidateRecurringAuthorization }
        return .select(match)
    }
    if let previous = previous, let match = index(previous) { return .select(match) }
    if let smart = multiSmartGroupIndex(candidates: candidates, testedNames: profile.names) {
        return .select(smart)
    }
    return .noSelection
}

func multiCaptureMatches(_ capture: MultiSwitchCapture, controller: MultiControllerIdentity,
                         profile: MultiProfileSnapshot, group: ProxyGroup, winner: String) -> Bool {
    capture.controller == controller && capture.profile.option.id == profile.option.id &&
        multiBytesEqual(capture.profile.option.path, profile.option.path) && capture.profile.data == profile.data &&
        capture.profile.version == profile.version && multiBytesEqual(capture.groupName, group.name) && multiBytesEqual(capture.now, group.now) &&
        group.all.contains(where: { multiBytesEqual($0, winner) })
}

func multiRunPermitted(closed: Bool, cancelled: Bool, tokenMatches: Bool, scheduled: Bool, armed: Bool) -> Bool {
    !closed && !cancelled && tokenMatches && (!scheduled || armed)
}

// Shared by the main-thread UI and the controller's background pre-PUT guard.
// Revocation after the final guard or after send cannot recall a PUT.
final class MultiSwitchAuthorization: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    func revoke() { lock.lock(); active = false; lock.unlock() }
    func permits() -> Bool { lock.lock(); defer { lock.unlock() }; return active }
}

// Snapshot I/O must never block the UI thread. A single serial worker also
// bounds stuck filesystem reads across repeated stop/restart attempts. A timeout
// resolves the logical request, but cannot interrupt a read already in the OS.
enum MultiValidationOutcome: Equatable { case passed, failed, timedOut, cancelled }

final class MultiSerialValidationQueue: @unchecked Sendable {
    private final class Request: @unchecked Sendable {
        let timeout: TimeInterval
        let work: @Sendable () -> Bool
        let completion: @Sendable (MultiValidationOutcome) -> Void
        var completed = false // Main-thread only.
        init(timeout: TimeInterval, work: @escaping @Sendable () -> Bool,
             completion: @escaping @Sendable (MultiValidationOutcome) -> Void) {
            self.timeout = max(0, timeout); self.work = work; self.completion = completion
        }
    }
    private let worker = DispatchQueue(label: "local.clashverge.snapshot-validation", qos: .utility)
    private var waiting: [Request] = [] // Main-thread only.
    private var active: Request?       // Retained until the physical read returns.

    func submit(timeout: TimeInterval, work: @escaping @Sendable () -> Bool,
                completion: @escaping @Sendable (MultiValidationOutcome) -> Void) {
        precondition(Thread.isMainThread)
        let request = Request(timeout: timeout, work: work, completion: completion)
        waiting.append(request)
        // If an earlier cancelled/timed-out call remains physically blocked,
        // bound this new request's wait without starting another OS read.
        if let current = active, current.completed {
            DispatchQueue.main.asyncAfter(deadline: .now() + request.timeout) { [weak self, weak request] in
                guard let self = self, let request = request,
                      self.waiting.contains(where: { $0 === request }) else { return }
                self.complete(request, .timedOut)
            }
        }
        pump()
    }

    func cancelAll() {
        precondition(Thread.isMainThread)
        let requests = (active.map { [$0] } ?? []) + waiting
        waiting.removeAll()
        for request in requests { complete(request, .cancelled) }
    }

    private func complete(_ request: Request, _ outcome: MultiValidationOutcome) {
        guard !request.completed else { return }
        request.completed = true
        waiting.removeAll { $0 === request }
        request.completion(outcome)
    }

    private func expire(_ request: Request) {
        guard !request.completed else { return }
        // No queued validation may bypass a stalled/overdue physical read.
        let pending = waiting
        waiting.removeAll()
        complete(request, .timedOut)
        for item in pending { complete(item, .timedOut) }
    }

    private func pump() {
        guard active == nil, !waiting.isEmpty else { return }
        let request = waiting.removeFirst()
        active = request
        // Healthy queued work gets its own full timeout only when it starts.
        // Compare on main-thread delivery too: a delayed timer must not allow
        // a late success through just because its callback happened to win.
        let deadline = DispatchTime.now() + request.timeout
        DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self, weak request] in
            guard let self = self, let request = request, self.active === request else { return }
            self.expire(request)
        }
        worker.async { [weak self] in
            let passed = request.work()
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                if self.active === request { self.active = nil }
                if DispatchTime.now() >= deadline { self.expire(request) }
                else { self.complete(request, passed ? .passed : .failed) }
                self.pump()
            }
        }
    }
}

private struct MultiPendingWinner {
    let profile: MultiProfileSnapshot
    let node: String
    let measurement: VerifiedMeasurement
}

private struct MultiPickerChoice {
    let profile: MultiProfileSnapshot
    let node: String
    var identity: MultiIdentity { MultiIdentity(profile: profile.option.id, node: node) }
}

func multiSelectTopN(rows: [MultiRow], visibleRows: [Int], count: Int) -> Set<MultiIdentity>? {
    guard count >= 1, count <= 2_000, !visibleRows.isEmpty else { return nil }
    var picked = Set<MultiIdentity>()
    for rowIndex in visibleRows.prefix(count) {
        guard rows.indices.contains(rowIndex) else { return nil }
        picked.insert(rows[rowIndex].identity)
    }
    return picked.isEmpty ? nil : picked
}

private final class MultiNodeCheckbox: NSButton {
    var nodeIdentity: MultiIdentity?
    var telemetryIdentity: TelemetryIdentity?
    private var isHovered = false { didSet { if oldValue != isHovered { needsDisplay = true } } }
    private var trackingAreaRef: NSTrackingArea?

    convenience init(checkboxWithTitle title: String, target: AnyObject?, action: Selector?) {
        self.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        setButtonType(.switch)
        isBordered = false
        setAccessibilityRole(.checkBox)
    }

    override var isFlipped: Bool { true }
    override var state: NSControl.StateValue { didSet { needsDisplay = true } }
    override var isEnabled: Bool { didSet { needsDisplay = true } }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingAreaRef = area
    }
    override func resetCursorRects() {
        super.resetCursorRects()
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }
    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if isEnabled { isHovered = true }
    }
    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
    }

    override func draw(_ dirtyRect: NSRect) {
        let size: CGFloat = 15
        let box = NSRect(x: floor((bounds.width - size) / 2), y: floor((bounds.height - size) / 2), width: size, height: size)
        let path = NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
        let checked = state == .on
        if checked {
            let fill = isEnabled ? MultiPalette.accent : MultiPalette.border
            fill.setFill(); path.fill()
            if isHovered && isEnabled {
                MultiPalette.accentInk.withAlphaComponent(0.12).setFill(); path.fill()
            }
            let tick = NSBezierPath()
            tick.move(to: NSPoint(x: box.minX + 3.6, y: box.midY + 0.3))
            tick.line(to: NSPoint(x: box.minX + 6.4, y: box.maxY - 4.1))
            tick.line(to: NSPoint(x: box.maxX - 3.4, y: box.minY + 4.2))
            (isEnabled ? MultiPalette.accentInk : MultiPalette.faint).setStroke()
            tick.lineWidth = 1.75
            tick.lineCapStyle = .round
            tick.lineJoinStyle = .round
            tick.stroke()
        } else {
            let fill = isEnabled ? (isHovered ? MultiPalette.selection : MultiPalette.elevated) : MultiPalette.panel
            fill.setFill(); path.fill()
            let stroke = !isEnabled ? MultiPalette.outline.withAlphaComponent(0.45)
                : (isHovered ? MultiPalette.accent : MultiPalette.muted.withAlphaComponent(0.72))
            stroke.setStroke(); path.lineWidth = 1.15; path.stroke()
        }
    }
}

final class MultiToggleCheckbox: NSButton {
    private var isHovered = false { didSet { if oldValue != isHovered { needsDisplay = true } } }
    private var trackingAreaRef: NSTrackingArea?
    var labelFontSize: CGFloat = 11.5 { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }

    convenience init(title: String, fontSize: CGFloat = 11.5) {
        self.init(frame: .zero)
        self.title = title
        self.labelFontSize = fontSize
        setButtonType(.switch)
        isBordered = false
        setAccessibilityRole(.checkBox)
    }

    override var isFlipped: Bool { true }
    override var title: String { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    override var state: NSControl.StateValue { didSet { needsDisplay = true } }
    override var isEnabled: Bool { didSet { needsDisplay = true } }

    private var textFont: NSFont { .systemFont(ofSize: labelFontSize, weight: .medium) }

    override var intrinsicContentSize: NSSize {
        let textW = ceil((title as NSString).size(withAttributes: [.font: textFont]).width)
        return NSSize(width: 15 + 6 + textW + 4, height: 22)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingAreaRef = area
    }
    override func resetCursorRects() {
        super.resetCursorRects()
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }
    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if isEnabled { isHovered = true }
    }
    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
    }

    override func draw(_ dirtyRect: NSRect) {
        let size: CGFloat = 14
        let box = NSRect(x: 1, y: floor((bounds.height - size) / 2), width: size, height: size)
        let path = NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: 3.5, yRadius: 3.5)
        let checked = state == .on
        if checked {
            let fill = isEnabled ? MultiPalette.accent : MultiPalette.border
            fill.setFill(); path.fill()
            let tick = NSBezierPath()
            tick.move(to: NSPoint(x: box.minX + 3.3, y: box.midY + 0.3))
            tick.line(to: NSPoint(x: box.minX + 6.0, y: box.maxY - 3.8))
            tick.line(to: NSPoint(x: box.maxX - 3.2, y: box.minY + 3.9))
            (isEnabled ? MultiPalette.accentInk : MultiPalette.faint).setStroke()
            tick.lineWidth = 1.65
            tick.lineCapStyle = .round
            tick.lineJoinStyle = .round
            tick.stroke()
        } else {
            let fill = isEnabled ? (isHovered ? MultiPalette.selection : MultiPalette.elevated) : MultiPalette.panel
            fill.setFill(); path.fill()
            let stroke = !isEnabled ? MultiPalette.outline.withAlphaComponent(0.45)
                : (isHovered ? MultiPalette.accent : MultiPalette.muted.withAlphaComponent(0.72))
            stroke.setStroke(); path.lineWidth = 1.15; path.stroke()
        }
        let ink = !isEnabled ? MultiPalette.faint.withAlphaComponent(0.7) : (isHovered ? MultiPalette.text : MultiPalette.text)
        let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byTruncatingTail
        let attr: [NSAttributedString.Key: Any] = [.font: textFont, .foregroundColor: ink, .paragraphStyle: paragraph]
        let textSize = (title as NSString).size(withAttributes: attr)
        let textRect = NSRect(x: box.maxX + 6, y: floor((bounds.height - textSize.height) / 2) - 0.5,
                              width: max(0, bounds.width - box.maxX - 7), height: textSize.height)
        (title as NSString).draw(in: textRect, withAttributes: attr)
    }
}

private func multiSameGroupContext(_ lhs: MultiGroupContext?, controller: MultiControllerIdentity,
                                   profile: MultiProfileSnapshot, candidates: [ProxyGroup]) -> Bool {
    guard let lhs else { return false }
    guard lhs.controller == controller,
          lhs.profile.option.id == profile.option.id,
          multiBytesEqual(lhs.profile.option.path, profile.option.path),
          lhs.profile.version == profile.version,
          lhs.profile.data == profile.data,
          lhs.groups.count == candidates.count else { return false }
    return zip(lhs.groups, candidates).allSatisfy { a, b in
        multiBytesEqual(a.name, b.name) && multiBytesEqual(a.now, b.now) &&
            a.all.count == b.all.count && zip(a.all, b.all).allSatisfy(multiBytesEqual)
    }
}

private struct MultiGroupContext {
    let controller: MultiControllerIdentity
    let profile: MultiProfileSnapshot
    let groups: [ProxyGroup]
}

private func multiHexColor(_ hex: UInt32, alpha: CGFloat = 1.0) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

private func multiIsDarkAppearance(_ appearance: NSAppearance) -> Bool {
    appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
}

// Scheme A uses opaque surfaces. Dynamic tokens keep labels and custom
// drawing in sync when the system appearance changes.
enum MultiPalette {
    private static func color(_ name: String, dark: UInt32, light: UInt32) -> NSColor {
        NSColor(name: NSColor.Name("ClashGraphite.\(name)")) { appearance in
            multiHexColor(multiIsDarkAppearance(appearance) ? dark : light)
        }
    }
    static let background = color("background", dark: 0x14171B, light: 0xF3F5F8)
    static let bar = color("bar", dark: 0x1A1E23, light: 0xF9FAFC)
    static let panel = color("panel", dark: 0x1C2026, light: 0xFFFFFF)
    static let elevated = color("elevated", dark: 0x232932, light: 0xEDF1F6)
    static let border = color("border", dark: 0x39414C, light: 0xC8D0DA)
    static let divider = color("divider", dark: 0x2C333D, light: 0xDFE4EB)
    static let text = color("text", dark: 0xEDF1F5, light: 0x202936)
    static let muted = color("muted", dark: 0xA8B2C0, light: 0x505E70)
    static let faint = color("faint", dark: 0x9DA9B9, light: 0x5E6B7C)
    static let accent = color("accent", dark: 0xA9C7FF, light: 0x284F98)
    static let accentInk = color("accentInk", dark: 0x182538, light: 0xFFFFFF)
    static let selection = color("selection", dark: 0x28364B, light: 0xE2EBFA)
    static let success = color("success", dark: 0x84D2B1, light: 0x246A4D)
    static let successSurface = color("successSurface", dark: 0x20332C, light: 0xE6F1EB)
    static let warning = color("warning", dark: 0xEDBF80, light: 0x815414)
    static let warningSurface = color("warningSurface", dark: 0x2E261A, light: 0xFDF3E2)
    static let danger = color("danger", dark: 0xF2A19C, light: 0xA83732)

    static var outline: NSColor {
        NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? muted : border
    }
    static var reducesMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
}

final class MultiResultRowView: NSTableRowView {
    var isCascadeHighlighted = false { didSet { if oldValue != isCascadeHighlighted { needsDisplay = true } } }
    var isRecentlyScored = false { didSet { if oldValue != isRecentlyScored { needsDisplay = true } } }
    var isActiveTesting = false { didSet { if oldValue != isActiveTesting { needsDisplay = true } } }
    var isCurrentActiveNode = false { didSet { if oldValue != isCurrentActiveNode { needsDisplay = true } } }
    var isAlternatingRow = false { didSet { if oldValue != isAlternatingRow { needsDisplay = true } } }
    var isHovered = false { didSet { if oldValue != isHovered { needsDisplay = true } } }
    private var flashIntensity: CGFloat = 0 { didSet { needsDisplay = true } }
    private var flashUsesSuccess: Bool = true
    private var flashTimer: Timer?
    override var isEmphasized: Bool { get { false } set {} }

    deinit { flashTimer?.invalidate() }

    func triggerFlash(success: Bool, duration: TimeInterval = 0.34) {
        flashTimer?.invalidate(); flashTimer = nil
        flashUsesSuccess = success
        guard !MultiPalette.reducesMotion else {
            flashIntensity = 0
            return
        }
        flashIntensity = 1.0
        let start = ProcessInfo.processInfo.systemUptime
        let t = Timer(timeInterval: 0.02, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let elapsed = (ProcessInfo.processInfo.systemUptime - start) / duration
            if MultiPalette.reducesMotion || elapsed >= 1.0 {
                self.flashIntensity = 0
                timer.invalidate()
                self.flashTimer = nil
            } else {
                let rem = CGFloat(1.0 - elapsed)
                self.flashIntensity = rem * rem
            }
        }
        RunLoop.main.add(t, forMode: .common)
        flashTimer = t
    }

    override func drawBackground(in dirtyRect: NSRect) {
        let b = bounds.insetBy(dx: 4, dy: 1)
        guard b.width > 4, b.height > 4 else { return }
        let path = NSBezierPath(roundedRect: b, xRadius: 6, yRadius: 6)
        if flashIntensity > 0.01 {
            let tint = flashUsesSuccess ? MultiPalette.successSurface : MultiPalette.selection
            (MultiPalette.panel.blended(withFraction: min(1.0, flashIntensity), of: tint) ?? tint).setFill()
            path.fill()
        } else if isCascadeHighlighted {
            MultiPalette.selection.setFill(); path.fill()
        } else if isRecentlyScored {
            MultiPalette.successSurface.setFill(); path.fill()
        } else if isActiveTesting {
            MultiPalette.elevated.setFill(); path.fill()
        } else if isHovered {
            (MultiPalette.panel.blended(withFraction: 0.65, of: MultiPalette.elevated) ?? MultiPalette.elevated).setFill()
            path.fill()
        } else if isCurrentActiveNode {
            (MultiPalette.panel.blended(withFraction: 0.28, of: MultiPalette.successSurface) ?? MultiPalette.panel).setFill()
            path.fill()
        } else if isAlternatingRow {
            (MultiPalette.panel.blended(withFraction: 0.24, of: MultiPalette.elevated) ?? MultiPalette.panel).setFill()
            path.fill()
        }
        if isCurrentActiveNode {
            let rail = NSRect(x: b.minX + 1, y: b.minY + 5, width: 2.5, height: max(4, b.height - 10))
            MultiPalette.success.setFill()
            NSBezierPath(roundedRect: rail, xRadius: 1.25, yRadius: 1.25).fill()
        }
        MultiPalette.divider.withAlphaComponent(0.75).setFill()
        NSRect(x: 8, y: bounds.maxY - 0.5, width: max(0, bounds.width - 16), height: 0.5).fill()
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let b = bounds.insetBy(dx: 4, dy: 1)
        guard b.width > 4, b.height > 4 else { return }
        let path = NSBezierPath(roundedRect: b, xRadius: 6, yRadius: 6)
        MultiPalette.selection.setFill(); path.fill()
        if isCurrentActiveNode {
            let rail = NSRect(x: b.minX + 1, y: b.minY + 5, width: 2.5, height: max(4, b.height - 10))
            MultiPalette.success.setFill()
            NSBezierPath(roundedRect: rail, xRadius: 1.25, yRadius: 1.25).fill()
        }
        if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
            MultiPalette.accent.setStroke(); path.lineWidth = 1; path.stroke()
        }
    }
}

final class MultiTableView: NSTableView {
    var onSpaceKey: (() -> Bool)?
    var onCopyKey: (() -> Bool)?
    var onReturnKey: (() -> Bool)?
    var onEscapeKey: (() -> Bool)?
    private var hoverTrackingArea: NSTrackingArea?
    private var hoveredRowIndex: Int = -1

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = hoverTrackingArea { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    private func setHoveredRow(_ newRow: Int) {
        guard newRow != hoveredRowIndex else { return }
        let oldRow = hoveredRowIndex
        hoveredRowIndex = newRow
        if oldRow >= 0, oldRow < numberOfRows,
           let rv = rowView(atRow: oldRow, makeIfNecessary: false) as? MultiResultRowView {
            rv.isHovered = false
        }
        if newRow >= 0, newRow < numberOfRows,
           let rv = rowView(atRow: newRow, makeIfNecessary: false) as? MultiResultRowView {
            rv.isHovered = true
        }
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let pt = convert(event.locationInWindow, from: nil)
        setHoveredRow(row(at: pt))
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        setHoveredRow(-1)
    }

    override func reloadData() {
        hoveredRowIndex = -1
        super.reloadData()
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 49 && mods.subtracting([.shift]).isEmpty {
            if onSpaceKey?() == true { return }
        }
        if (event.keyCode == 36 || event.keyCode == 76) && mods.isEmpty {
            if onReturnKey?() == true { return }
        }
        if event.keyCode == 53 && mods.isEmpty {
            if onEscapeKey?() == true { return }
        }
        if event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() == "c" {
            if onCopyKey?() == true { return }
        }
        super.keyDown(with: event)
    }
}

enum MultiDockVisualState: Equatable {
    case idle
    case racing(progress: CGFloat)
    case crossProfilePending(ready: Bool)
    case switchedConfirmed
}

// Preserve the existing view API while replacing the old glass treatment.
enum MultiClearGlassStyle {
    case clearPrimary, clearSecondary, clearSubtle, clearDanger
    case frostedCard, frostedDock, darkEmeraldPill, warningBanner
}

final class MultiClearAmbientCanvas: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        MultiPalette.background.setFill(); bounds.fill()
        MultiPalette.bar.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 54).fill()
        MultiPalette.divider.setFill()
        NSRect(x: 0, y: 53, width: bounds.width, height: 1).fill()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        invalidateAppearance()
    }
    func invalidateAppearance() {
        func redraw(_ view: NSView) {
            view.needsDisplay = true
            for child in view.subviews { redraw(child) }
        }
        redraw(self)
    }
}

final class MultiClearFrostedSurface: NSView {
    var style: MultiClearGlassStyle { didSet { needsDisplay = true } }
    var cornerRadius: CGFloat { didSet { needsDisplay = true } }
    var isCapsule: Bool { didSet { needsDisplay = true } }
    var isInteractive: Bool = false { didSet { window?.invalidateCursorRects(for: self); needsDisplay = true } }
    var onAccessibilityPress: (() -> Void)?
    private var isHovered: Bool = false { didSet { if oldValue != isHovered { needsDisplay = true } } }
    private var trackingAreaRef: NSTrackingArea?
    var dockState: MultiDockVisualState = .idle { didSet { if oldValue != dockState { needsDisplay = true } } }
    var dockVisualState: MultiDockVisualState {
        get { dockState }
        set { dockState = newValue }
    }

    init(style: MultiClearGlassStyle, cornerRadius: CGFloat = 14, isCapsule: Bool = false) {
        self.style = style; self.cornerRadius = cornerRadius; self.isCapsule = isCapsule
        super.init(frame: .zero)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingAreaRef = area
    }
    override func resetCursorRects() {
        super.resetCursorRects()
        if isInteractive { addCursorRect(bounds, cursor: .pointingHand) }
    }
    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if isInteractive { isHovered = true }
    }
    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
    }
    override func accessibilityPerformPress() -> Bool {
        if isInteractive, let onAccessibilityPress {
            onAccessibilityPress()
            return true
        }
        return super.accessibilityPerformPress()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard bounds.width > 2, bounds.height > 2 else { return }
        let r = style == .frostedDock ? 12 : (isCapsule ? min(7, bounds.height / 2) : cornerRadius)
        let insetRect = bounds.insetBy(dx: 1, dy: 1)
        let path = NSBezierPath(roundedRect: insetRect, xRadius: r, yRadius: r)
        var fill: NSColor
        var stroke: NSColor = MultiPalette.outline
        switch style {
        case .darkEmeraldPill:
            fill = MultiPalette.successSurface
            stroke = MultiPalette.success.withAlphaComponent(0.35)
        case .warningBanner:
            fill = MultiPalette.warningSurface
            stroke = MultiPalette.warning.withAlphaComponent(0.45)
        case .clearPrimary:
            fill = MultiPalette.selection
            stroke = MultiPalette.accent.withAlphaComponent(0.35)
        case .clearSecondary:
            fill = MultiPalette.elevated
        case .clearDanger:
            fill = MultiPalette.elevated
            stroke = MultiPalette.danger.withAlphaComponent(0.42)
        default:
            fill = MultiPalette.panel
        }
        if style == .frostedDock {
            switch dockState {
            case .switchedConfirmed:
                fill = MultiPalette.panel.blended(withFraction: 0.42, of: MultiPalette.successSurface) ?? MultiPalette.panel
                stroke = MultiPalette.success.withAlphaComponent(0.68)
            case .racing:
                stroke = MultiPalette.outline.blended(withFraction: 0.42, of: MultiPalette.accent) ?? MultiPalette.outline
            case .crossProfilePending(let ready):
                if ready {
                    stroke = MultiPalette.accent.withAlphaComponent(0.62)
                }
            case .idle:
                break
            }
        } else if isInteractive && isHovered {
            fill = fill.blended(withFraction: 0.35, of: MultiPalette.selection) ?? fill
            stroke = MultiPalette.muted
        }
        fill.setFill()
        path.fill()
        stroke.setStroke()
        path.lineWidth = 1
        path.stroke()
        if style == .frostedDock, case .racing(let progress) = dockState, progress > 0.002 {
            NSGraphicsContext.saveGraphicsState()
            path.addClip()
            let barW = max(8, insetRect.width * min(1, max(0, progress)))
            MultiPalette.accent.withAlphaComponent(0.55).setFill()
            NSRect(x: insetRect.minX, y: insetRect.minY, width: barW, height: 1.5).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
    }
}

final class MultiClearGlassButton: NSButton {
    var glassStyle: MultiClearGlassStyle = .clearSecondary { didSet { needsDisplay = true } }
    var isProminent = false { didSet { needsDisplay = true } }
    var symbolName: String? { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    var pillHeight: CGFloat = 30 { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    var hPadding: CGFloat = 12 { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    var fontSize: CGFloat = 12 { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    var leadingDotColor: NSColor? { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    private var isHovered = false { didSet { animateHoverIfNeeded() } }
    private var hoverProgress: CGFloat = 0 { didSet { needsDisplay = true } }
    private var hoverTimer: Timer?
    private var isPressedVisual = false { didSet { needsDisplay = true } }
    private var trackingAreaRef: NSTrackingArea?
    private var confirmResetTimer: Timer?
    private var savedBeforeConfirm: (title: String, symbol: String?, style: MultiClearGlassStyle)?
    override var title: String { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    override var isEnabled: Bool { didSet { if !isEnabled { isHovered = false; isPressedVisual = false }; window?.invalidateCursorRects(for: self); needsDisplay = true } }

    deinit {
        hoverTimer?.invalidate()
        confirmResetTimer?.invalidate()
    }

    convenience init(title: String, symbol: String? = nil, style: MultiClearGlassStyle = .clearSecondary,
                     height: CGFloat = 30, hPadding: CGFloat = 12, fontSize: CGFloat = 12) {
        self.init(frame: .zero)
        self.title = title; symbolName = symbol; glassStyle = style
        pillHeight = height; self.hPadding = hPadding; self.fontSize = fontSize
        isBordered = false; bezelStyle = .regularSquare
        setButtonType(.momentaryPushIn)
    }
    override var isFlipped: Bool { true }
    private var labelFont: NSFont { .systemFont(ofSize: fontSize, weight: .semibold) }

    func flashConfirmation(title confirmTitle: String, symbol confirmSymbol: String = "checkmark", duration: TimeInterval = 1.5) {
        confirmResetTimer?.invalidate(); confirmResetTimer = nil
        if savedBeforeConfirm == nil {
            savedBeforeConfirm = (self.title, self.symbolName, self.glassStyle)
        }
        self.title = confirmTitle
        self.symbolName = confirmSymbol
        self.glassStyle = .darkEmeraldPill
        confirmResetTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            guard let self, let saved = self.savedBeforeConfirm else { return }
            self.savedBeforeConfirm = nil
            self.confirmResetTimer = nil
            self.title = saved.title
            self.symbolName = saved.symbol
            self.glassStyle = saved.style
        }
    }

    private func animateHoverIfNeeded() {
        let target: CGFloat = isHovered ? 1.0 : 0.0
        hoverTimer?.invalidate(); hoverTimer = nil
        if MultiPalette.reducesMotion || abs(hoverProgress - target) < 0.01 {
            hoverProgress = target
            return
        }
        let start = hoverProgress
        let t0 = ProcessInfo.processInfo.systemUptime
        let duration: TimeInterval = 0.13
        let t = Timer(timeInterval: 0.016, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let p = min(1.0, (ProcessInfo.processInfo.systemUptime - t0) / duration)
            let eased = 1.0 - pow(1.0 - p, 3.0)
            self.hoverProgress = start + (target - start) * CGFloat(eased)
            if p >= 1.0 || MultiPalette.reducesMotion {
                self.hoverProgress = target
                timer.invalidate()
                self.hoverTimer = nil
            }
        }
        RunLoop.main.add(t, forMode: .common)
        hoverTimer = t
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area); trackingAreaRef = area
    }
    override func resetCursorRects() {
        super.resetCursorRects()
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }
    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if isEnabled { isHovered = true }
    }
    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false; isPressedVisual = false
    }
    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isPressedVisual = true
        super.mouseDown(with: event)
        isPressedVisual = false
    }
    private func resolvedSymbolWidth() -> CGFloat {
        guard let symbol = symbolName,
              let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil),
              let configured = image.withSymbolConfiguration(.init(pointSize: fontSize - 1, weight: .semibold)) else {
            return symbolName == nil ? 0 : fontSize + 5
        }
        return max(fontSize + 4, ceil(configured.size.width) + 5)
    }

    override var intrinsicContentSize: NSSize {
        let textW = ceil((title as NSString).size(withAttributes: [.font: labelFont]).width)
        let iconW: CGFloat = symbolName == nil ? 0 : resolvedSymbolWidth()
        return NSSize(width: hPadding * 2 + (leadingDotColor == nil ? 0 : 12) + iconW + textW + 2,
                      height: pillHeight)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard bounds.width > 2, bounds.height > 2 else { return }
        let b = bounds
        let applyPressScale = isPressedVisual && isEnabled && !MultiPalette.reducesMotion
        if applyPressScale, let ctx = NSGraphicsContext.current?.cgContext {
            ctx.saveGState()
            ctx.translateBy(x: b.midX, y: b.midY)
            ctx.scaleBy(x: 0.97, y: 0.97)
            ctx.translateBy(x: -b.midX, y: -b.midY)
        }
        defer {
            if applyPressScale, let ctx = NSGraphicsContext.current?.cgContext {
                ctx.restoreGState()
            }
        }
        let prominent = glassStyle == .clearPrimary && isProminent && isEnabled
        let selected = glassStyle == .clearPrimary && isEnabled
        var fill: NSColor = prominent ? MultiPalette.accent :
            (selected ? MultiPalette.selection : MultiPalette.elevated)
        var ink: NSColor = MultiPalette.text
        if !isEnabled {
            ink = MultiPalette.faint.withAlphaComponent(0.62)
            fill = MultiPalette.panel.blended(withFraction: 0.35, of: MultiPalette.elevated) ?? MultiPalette.panel
        }
        else if prominent { ink = MultiPalette.accentInk }
        else if selected { ink = MultiPalette.accent }
        else if glassStyle == .clearDanger { ink = MultiPalette.danger }
        else if glassStyle == .darkEmeraldPill { ink = MultiPalette.success; fill = MultiPalette.successSurface }
        else if glassStyle == .clearSubtle { ink = MultiPalette.muted; fill = MultiPalette.panel }
        if isPressedVisual && isEnabled {
            fill = fill.blended(withFraction: 0.14, of: ink) ?? fill
        } else if hoverProgress > 0.01 && isEnabled {
            let hoverTarget: NSColor = prominent
                ? (fill.blended(withFraction: 0.10, of: .white) ?? fill)
                : (selected ? (MultiPalette.selection.blended(withFraction: 0.12, of: MultiPalette.accent) ?? MultiPalette.selection)
                            : (glassStyle == .clearSubtle ? MultiPalette.elevated : (MultiPalette.elevated.blended(withFraction: 0.25, of: MultiPalette.selection) ?? MultiPalette.elevated)))
            fill = fill.blended(withFraction: hoverProgress, of: hoverTarget) ?? fill
        }
        let radius: CGFloat = min(7, b.height / 2)
        let path = NSBezierPath(roundedRect: b.insetBy(dx: 1, dy: 1), xRadius: radius, yRadius: radius)
        fill.setFill(); path.fill()
        let focused = window?.firstResponder === self
        let baseStroke: NSColor = !isEnabled ? MultiPalette.outline.withAlphaComponent(0.45)
            : (prominent ? MultiPalette.accent : (glassStyle == .darkEmeraldPill ? MultiPalette.success.withAlphaComponent(0.42) : (selected ? MultiPalette.accent.withAlphaComponent(0.45) : MultiPalette.outline)))
        let hoverStroke: NSColor = prominent ? MultiPalette.accent : (selected ? MultiPalette.accent : MultiPalette.muted)
        let strokeColor: NSColor = focused ? MultiPalette.accent
            : (hoverProgress > 0.01 && isEnabled ? (baseStroke.blended(withFraction: hoverProgress, of: hoverStroke) ?? hoverStroke) : baseStroke)
        strokeColor.setStroke()
        path.lineWidth = focused ? 2 : 1
        path.stroke()

        let attr: [NSAttributedString.Key: Any] = [.font: labelFont, .foregroundColor: ink]
        let textSize = (title as NSString).size(withAttributes: attr)
        let iconW: CGFloat = symbolName == nil ? 0 : resolvedSymbolWidth()
        let dotW: CGFloat = leadingDotColor == nil ? 0 : 11
        let textW = min(textSize.width, max(0, b.width - hPadding * 2 - iconW - dotW))
        var cursorX = max(hPadding, (b.width - dotW - iconW - textW) / 2)
        let yShift: CGFloat = isPressedVisual && isEnabled ? 0.5 : 0
        if let dot = leadingDotColor {
            (isEnabled ? dot : MultiPalette.faint).setFill()
            NSBezierPath(ovalIn: NSRect(x: cursorX, y: (b.height - 6) / 2 + yShift, width: 6, height: 6)).fill()
            cursorX += 11
        }
        if let symbol = symbolName, let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil),
           let configured = image.withSymbolConfiguration(.init(pointSize: fontSize - 1, weight: .semibold)),
           let tinted = configured.copy() as? NSImage {
            tinted.lockFocus(); ink.set()
            NSRect(origin: .zero, size: tinted.size).fill(using: .sourceAtop)
            tinted.unlockFocus()
            tinted.draw(in: NSRect(x: cursorX, y: (b.height - tinted.size.height) / 2 + yShift,
                                  width: tinted.size.width, height: tinted.size.height))
            cursorX += ceil(tinted.size.width) + 5
        }
        let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byTruncatingTail
        var textAttr = attr; textAttr[.paragraphStyle] = paragraph
        (title as NSString).draw(in: NSRect(x: cursorX, y: (b.height - textSize.height) / 2 - 0.5 + yShift,
                                          width: textW + 2, height: textSize.height), withAttributes: textAttr)
    }
}

final class MultiChampionCardView: NSView {
    var crownPulseIntensity: CGFloat = 0 { didSet { needsDisplay = true } }
    var isCrossProfileReady = false { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 14, yRadius: 14)
        let pulse = MultiPalette.reducesMotion ? 0 : min(1, max(0, crownPulseIntensity))
        let feedback = pulse * 0.36
        (MultiPalette.panel.blended(withFraction: feedback, of: MultiPalette.selection) ?? MultiPalette.panel).setFill()
        path.fill()
        let strokeColor: NSColor
        if pulse > 0.01 {
            strokeColor = MultiPalette.outline.blended(withFraction: pulse * 0.65, of: MultiPalette.accent) ?? MultiPalette.accent
        } else if isCrossProfileReady {
            strokeColor = MultiPalette.success.withAlphaComponent(0.55)
        } else {
            strokeColor = MultiPalette.outline
        }
        strokeColor.setStroke(); path.lineWidth = 1; path.stroke()
    }
}

final class MultiTelemetryStripView: NSView {
    struct Item {
        let title: String
        let value: String
        let valueColor: NSColor
    }
    var items: [Item] = [
        Item(title: "延迟", value: "—", valueColor: MultiPalette.faint),
        Item(title: "抖动", value: "—", valueColor: MultiPalette.faint),
        Item(title: "丢包", value: "—", valueColor: MultiPalette.faint)
    ] { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard bounds.width > 24, bounds.height > 16 else { return }
        let b = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: b, xRadius: 8, yRadius: 8)
        let fill = MultiPalette.panel.blended(withFraction: 0.55, of: MultiPalette.background) ?? MultiPalette.background
        fill.setFill(); path.fill()
        MultiPalette.divider.setStroke(); path.lineWidth = 1; path.stroke()

        guard !items.isEmpty else { return }
        let count = items.count
        let colW = b.width / CGFloat(count)
        let capFont = NSFont.systemFont(ofSize: 9.5, weight: .medium)
        let valFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        let para = NSMutableParagraphStyle(); para.lineBreakMode = .byTruncatingTail

        for (i, item) in items.enumerated() {
            let x = b.minX + CGFloat(i) * colW
            if i > 0 {
                MultiPalette.divider.setFill()
                NSRect(x: floor(x), y: b.minY + 7, width: 1, height: max(4, b.height - 14)).fill()
            }
            let capAttr: [NSAttributedString.Key: Any] = [.font: capFont, .foregroundColor: MultiPalette.muted, .paragraphStyle: para]
            let valAttr: [NSAttributedString.Key: Any] = [.font: valFont, .foregroundColor: item.valueColor, .paragraphStyle: para]
            let capSize = (item.title as NSString).size(withAttributes: capAttr)
            let valSize = (item.value as NSString).size(withAttributes: valAttr)
            let totalH = capSize.height + 2 + valSize.height
            let topY = b.minY + max(4, floor((b.height - totalH) / 2))
            let padX: CGFloat = 10
            let availW = max(8, colW - padX * 2)
            (item.title as NSString).draw(in: NSRect(x: x + padX, y: topY, width: availW, height: capSize.height), withAttributes: capAttr)
            (item.value as NSString).draw(in: NSRect(x: x + padX, y: topY + capSize.height + 2, width: availW, height: valSize.height), withAttributes: valAttr)
        }
    }
}

struct MultiLiveProgress: Equatable {
    let phase: MultiBatchProgress.Phase
    let receivedBytes: Int64
    let expectedBytes: Int64
    let bytesPerSecond: Double
    let updatedAt: TimeInterval
}

private func multiFormatBytes(_ bytes: Int64) -> String {
    let mib = Double(bytes) / 1_048_576
    if mib >= 1.0 { return String(format: "%.1f MiB", mib) }
    let kib = Double(bytes) / 1024
    return String(format: "%.0f KiB", max(0, kib))
}

final class MultiSpeedBarCellView: NSTableCellView {
    var speedText = "—" { didSet { needsDisplay = true; setAccessibilityValue(speedText) } }
    var fraction: CGFloat = 0 { didSet { needsDisplay = true } }
    var isTesting = false { didSet { needsDisplay = true } }
    var isActiveTesting = false { didSet { needsDisplay = true } }
    var isTopRoute = false { didSet { needsDisplay = true } }
    var motionPhase: CGFloat = 0 { didSet { if isTesting && isActiveTesting { needsDisplay = true } } }
    override var isFlipped: Bool { true }

    func configure(text: String, fraction: CGFloat, isTesting: Bool,
                   isActiveTesting: Bool = false, motionPhase: CGFloat = 0, isTopRoute: Bool = false) {
        speedText = text; self.fraction = max(0, min(1, fraction)); self.isTesting = isTesting
        self.isActiveTesting = isActiveTesting; self.motionPhase = motionPhase; self.isTopRoute = isTopRoute
        setAccessibilityElement(true); setAccessibilityRole(.staticText)
        setAccessibilityLabel("验证吞吐")
        setAccessibilityValue(text)
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let b = bounds
        guard b.width > 12, b.height > 10 else { return }
        let measured = speedText != "—"
        let text = speedText
        let textColor: NSColor = isTesting ? (isActiveTesting ? MultiPalette.accent : MultiPalette.faint)
            : (measured ? (isTopRoute ? MultiPalette.accent : MultiPalette.text) : MultiPalette.faint)
        let attr: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: (isTopRoute || (isTesting && isActiveTesting)) ? .semibold : (measured ? .medium : .regular)),
            .foregroundColor: textColor
        ]
        let size = (text as NSString).size(withAttributes: attr)
        let showBar = (isTesting && isActiveTesting) || (!isTesting && measured && fraction > 0.005)
        let y: CGFloat = showBar ? 4.5 : (b.height - size.height) / 2
        (text as NSString).draw(in: NSRect(x: max(4, b.width - size.width - 8), y: y,
                                         width: size.width + 2, height: size.height), withAttributes: attr)
        guard showBar else { return }
        let track = NSRect(x: 8, y: b.height - 6.5, width: b.width - 16, height: 2.5)
        MultiPalette.divider.setFill()
        NSBezierPath(roundedRect: track, xRadius: 1.25, yRadius: 1.25).fill()
        if isTesting {
            if fraction > 0.005 {
                let fillW = max(3, track.width * fraction)
                let fillRect = NSRect(x: track.minX, y: track.minY, width: fillW, height: track.height)
                MultiPalette.accent.setFill()
                let fillPath = NSBezierPath(roundedRect: fillRect, xRadius: 1.25, yRadius: 1.25)
                fillPath.fill()
                if !MultiPalette.reducesMotion {
                    let pulseW = min(fillW, max(16, track.width * 0.28))
                    let travel = fillW + pulseW
                    let rawX = track.minX - pulseW + travel * motionPhase
                    let shimmerRect = NSRect(x: rawX, y: track.minY, width: pulseW, height: track.height)
                    NSGraphicsContext.saveGraphicsState()
                    fillPath.addClip()
                    if let grad = NSGradient(colors: [
                        NSColor.white.withAlphaComponent(0.0),
                        NSColor.white.withAlphaComponent(0.58),
                        NSColor.white.withAlphaComponent(0.0)
                    ]) {
                        grad.draw(in: shimmerRect, angle: 0)
                    }
                    NSGraphicsContext.restoreGraphicsState()
                }
            } else if !MultiPalette.reducesMotion {
                let shuttleW = max(16, track.width * 0.30)
                let travel = track.width - shuttleW
                let t = 0.5 - 0.5 * cos(motionPhase * .pi * 2)
                let shuttleRect = NSRect(x: track.minX + travel * t, y: track.minY,
                                         width: shuttleW, height: track.height)
                MultiPalette.accent.setFill()
                NSBezierPath(roundedRect: shuttleRect, xRadius: 1.25, yRadius: 1.25).fill()
            } else {
                let width = track.width * 0.24
                MultiPalette.accent.withAlphaComponent(0.65).setFill()
                NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: width, height: track.height),
                             xRadius: 1.25, yRadius: 1.25).fill()
            }
        } else {
            let width = max(3, track.width * fraction)
            let barColor = isTopRoute ? MultiPalette.success : MultiPalette.accent
            barColor.setFill()
            NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: width, height: track.height),
                         xRadius: 1.25, yRadius: 1.25).fill()
        }
    }
}

final class MultiSparklineView: NSView {
    var points: [CGFloat] = [] { didSet { needsDisplay = true } }
    var strokeColor: NSColor = MultiPalette.accent { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        guard points.count > 1, bounds.width > 8, bounds.height > 8 else { return }
        let padX: CGFloat = 3
        let padTop: CGFloat = 4
        let padBottom: CGFloat = 3
        let usableW = max(1, bounds.width - padX * 2)
        let usableH = max(1, bounds.height - padTop - padBottom)
        let coords: [NSPoint] = points.enumerated().map { i, pt in
            let clamped = max(0.05, min(1.0, pt))
            return NSPoint(
                x: padX + CGFloat(i) * usableW / CGFloat(points.count - 1),
                y: padTop + (1.0 - clamped) * usableH
            )
        }
        let curve = NSBezierPath()
        curve.move(to: coords[0])
        if coords.count == 2 {
            curve.line(to: coords[1])
        } else {
            for i in 1..<coords.count {
                let prev = coords[i - 1]
                let curr = coords[i]
                let mid = NSPoint(x: (prev.x + curr.x) / 2, y: (prev.y + curr.y) / 2)
                if i == 1 {
                    curve.line(to: mid)
                } else {
                    curve.curve(to: mid, controlPoint1: prev, controlPoint2: prev)
                }
            }
            if let last = coords.last { curve.line(to: last) }
        }
        let area = curve.copy() as! NSBezierPath
        if let last = coords.last, let first = coords.first {
            area.line(to: NSPoint(x: last.x, y: bounds.height - padBottom))
            area.line(to: NSPoint(x: first.x, y: bounds.height - padBottom))
            area.close()
            NSGraphicsContext.saveGraphicsState()
            area.addClip()
            if let grad = NSGradient(colors: [
                strokeColor.withAlphaComponent(0.22),
                strokeColor.withAlphaComponent(0.0)
            ]) {
                grad.draw(in: bounds, angle: 90)
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        strokeColor.setStroke()
        curve.lineWidth = 1.6; curve.lineCapStyle = .round; curve.lineJoinStyle = .round
        curve.stroke()
        if let last = coords.last {
            let halo = NSRect(x: last.x - 3, y: last.y - 3, width: 6, height: 6)
            MultiPalette.panel.setFill()
            NSBezierPath(ovalIn: halo).fill()
            let dot = NSRect(x: last.x - 2, y: last.y - 2, width: 4, height: 4)
            strokeColor.setFill()
            NSBezierPath(ovalIn: dot).fill()
        }
    }
}

// Keep track (sublayer 0) -> fill (sublayer 0) hierarchy intact for tests.
final class MultiProgressView: NSView {
    private let track = CALayer()
    private let fill = CALayer()
    private let pulse = CAGradientLayer()
    private(set) var fraction: CGFloat = 0
    private(set) var isMeasuring = false
    private(set) var motionPhase: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(track); track.addSublayer(fill); track.addSublayer(pulse)
        track.cornerRadius = 2; fill.cornerRadius = 2; pulse.cornerRadius = 2
        track.masksToBounds = true
        fill.anchorPoint = .zero
        pulse.anchorPoint = .zero
        pulse.startPoint = CGPoint(x: 0, y: 0.5)
        pulse.endPoint = CGPoint(x: 1, y: 0.5)
        pulse.isHidden = true
        setAccessibilityElement(true); setAccessibilityRole(.progressIndicator)
        setAccessibilityLabel("测速进度")
    }
    required init?(coder: NSCoder) { nil }
    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        track.frame = NSRect(x: 0, y: (bounds.height - 4) / 2, width: bounds.width, height: 4)
        fill.bounds = NSRect(x: 0, y: 0, width: bounds.width, height: 4)
        fill.position = .zero
        updateColors()
        CATransaction.commit()
        updatePulseFrame()
    }
    private func updateColors() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            track.backgroundColor = MultiPalette.divider.cgColor
            fill.backgroundColor = MultiPalette.accent.cgColor
            pulse.colors = [
                NSColor.white.withAlphaComponent(0.0).cgColor,
                NSColor.white.withAlphaComponent(0.62).cgColor,
                NSColor.white.withAlphaComponent(0.0).cgColor
            ]
        }
        CATransaction.commit()
    }
    private func updatePulseFrame() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        guard isMeasuring && !MultiPalette.reducesMotion && bounds.width > 12 else {
            pulse.isHidden = true
            CATransaction.commit()
            return
        }
        let spanWidth = fraction > 0.04 ? max(26, bounds.width * fraction) : bounds.width
        let pulseW = min(spanWidth, max(24, bounds.width * 0.28))
        let travel = spanWidth + pulseW
        let rawX = -pulseW + travel * motionPhase
        let startX = max(0, rawX)
        let endX = min(spanWidth, rawX + pulseW)
        let visibleW = max(0, endX - startX)
        pulse.frame = NSRect(x: startX, y: 0, width: visibleW, height: 4)
        pulse.isHidden = visibleW <= 0.5
        CATransaction.commit()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }
    func setFraction(_ value: CGFloat, animated: Bool = true) {
        let value = max(0, min(1, value))
        let previous = fill.presentation()?.transform.m11 ?? fill.transform.m11
        let changed = abs(value - fraction) > 0.0001
        fraction = value
        setAccessibilityValue(NSNumber(value: Double(value) * 100))
        CATransaction.begin(); CATransaction.setDisableActions(true)
        fill.transform = CATransform3DMakeScale(value, 1, 1)
        CATransaction.commit()
        if changed && animated && !MultiPalette.reducesMotion && value > 0 {
            let animation = CABasicAnimation(keyPath: "transform.scale.x")
            animation.fromValue = previous; animation.toValue = value
            animation.duration = 0.45; animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            fill.add(animation, forKey: "progress")
        } else if MultiPalette.reducesMotion || !animated || value == 0 {
            fill.removeAnimation(forKey: "progress")
        }
        updatePulseFrame()
    }
    func setMeasuring(_ measuring: Bool, motionPhase: CGFloat) {
        isMeasuring = measuring
        self.motionPhase = motionPhase
        updatePulseFrame()
    }
    func finishMotion() { isMeasuring = false; fill.removeAllAnimations(); updatePulseFrame(); updateColors() }
}

final class MultiTableHeaderCell: NSTableHeaderCell {
    var sortDirection: Int = 0 // 0 = none, 1 = ascending, -1 = descending
    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        MultiPalette.panel.setFill(); cellFrame.fill()
        MultiPalette.divider.setFill()
        NSRect(x: cellFrame.minX, y: cellFrame.maxY - 1, width: cellFrame.width, height: 1).fill()
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment; paragraph.lineBreakMode = .byTruncatingTail
        let font = NSFont.systemFont(ofSize: 11, weight: sortDirection == 0 ? .medium : .semibold)
        let textColor = sortDirection == 0 ? MultiPalette.muted : MultiPalette.accent
        let indicatorReserve: CGFloat = sortDirection == 0 ? 0 : 12
        let leadPad: CGFloat = alignment == .left ? 6 : 4
        let trailPad: CGFloat = alignment == .right ? 8 : 4
        let textH = (stringValue as NSString).size(withAttributes: [.font: font]).height
        let textRect = NSRect(x: cellFrame.minX + leadPad, y: cellFrame.midY - textH / 2,
                              width: max(0, cellFrame.width - leadPad - trailPad - indicatorReserve),
                              height: textH)
        (stringValue as NSString).draw(in: textRect,
                                      withAttributes: [.font: font, .foregroundColor: textColor,
                                                       .paragraphStyle: paragraph])
        if sortDirection != 0 && cellFrame.width >= 24 {
            let triW: CGFloat = 6, triH: CGFloat = 4
            let cx = cellFrame.maxX - 9, cy = cellFrame.midY
            let path = NSBezierPath()
            if sortDirection > 0 {
                // Upward triangle (flipped coordinates in header view: smaller y is up)
                path.move(to: NSPoint(x: cx, y: cy - triH / 2))
                path.line(to: NSPoint(x: cx + triW / 2, y: cy + triH / 2))
                path.line(to: NSPoint(x: cx - triW / 2, y: cy + triH / 2))
            } else {
                path.move(to: NSPoint(x: cx, y: cy + triH / 2))
                path.line(to: NSPoint(x: cx + triW / 2, y: cy - triH / 2))
                path.line(to: NSPoint(x: cx - triW / 2, y: cy - triH / 2))
            }
            path.close()
            MultiPalette.accent.setFill()
            path.fill()
        }
    }
}

final class MultiSurfaceView: NSView {
    private let baseFill: NSColor
    private let fillAlpha: CGFloat
    private let baseBorder: NSColor?
    private let borderAlpha: CGFloat
    private let radius: CGFloat
    private let lineWidth: CGFloat

    init(fill: NSColor = MultiPalette.panel, fillAlpha: CGFloat = 1.0,
         border: NSColor? = MultiPalette.divider, borderAlpha: CGFloat = 0.65,
         cornerRadius: CGFloat = 10, borderWidth: CGFloat = 1) {
        self.baseFill = fill
        self.fillAlpha = fillAlpha
        self.baseBorder = border
        self.borderAlpha = borderAlpha
        self.radius = cornerRadius
        self.lineWidth = borderWidth
        super.init(frame: .zero)
        self.wantsLayer = true
    }
    required init?(coder: NSCoder) { nil }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        guard let layer = self.layer else { return }
        layer.cornerRadius = radius
        if #available(macOS 10.15, *) { layer.cornerCurve = .continuous }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let resolvedFill = fillAlpha < 1.0 ? baseFill.withAlphaComponent(fillAlpha) : baseFill
            layer.backgroundColor = resolvedFill.cgColor
            if let baseBorder = baseBorder, lineWidth > 0 {
                let resolvedBorder = borderAlpha < 1.0 ? baseBorder.withAlphaComponent(borderAlpha) : baseBorder
                layer.borderColor = resolvedBorder.cgColor
                layer.borderWidth = lineWidth
            } else {
                layer.borderWidth = 0
                layer.borderColor = nil
            }
        }
    }
}

private final class MultiFlippedClipDocView: NSView {
    override var isFlipped: Bool { true }
}

final class MultiAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate,
                              NSTableViewDataSource, NSTableViewDelegate, NSComboBoxDelegate {
    private let root = ProfileRegistry.defaultRoot
    private let telemetryStore = TelemetryHistoryStore()
    private let schedule = TestSchedule() // Always disarmed at launch.
    private let patrolSchedule = TestSchedule() // Always disarmed at launch.
    private var timer: Timer?
    private var window: NSWindow!
    private let profileTable = NSTableView(), resultTable = MultiTableView()
    private let selectAllProfilesButton = MultiClearGlassButton(title: "全选", style: .clearSecondary, height: 24, hPadding: 10, fontSize: 11)
    private let clearProfilesButton = MultiClearGlassButton(title: "清空", style: .clearSubtle, height: 24, hPadding: 10, fontSize: 11)
    private let refreshButton = MultiClearGlassButton(title: "刷新配置", symbol: "arrow.clockwise", style: .clearSecondary, height: 24, hPadding: 10, fontSize: 11)
    private let dedupToggleButton = MultiClearGlassButton(title: "去重", symbol: "square.stack.3d.down.right", style: .clearPrimary, height: 24, hPadding: 9, fontSize: 10.5)
    private let advancedToggleButton = MultiClearGlassButton(title: "参数", symbol: "slider.horizontal.3", style: .clearSecondary, height: 30, hPadding: 11, fontSize: 11.5)
    private let presetEcoButton = MultiClearGlassButton(title: "省流", style: .clearSubtle, height: 24, hPadding: 10, fontSize: 11)
    private let presetBalancedButton = MultiClearGlassButton(title: "均衡 · 推荐", style: .clearPrimary, height: 24, hPadding: 11, fontSize: 11)
    private let presetAccurateButton = MultiClearGlassButton(title: "精准", style: .clearSubtle, height: 24, hPadding: 10, fontSize: 11)
    private let funnelButton = MultiClearGlassButton(title: "帮我找更快的", symbol: "sparkles", style: .clearPrimary, height: 32, hPadding: 16, fontSize: 12.5)
    private let loadTestButton = MultiClearGlassButton(title: "加压验证 · 20M", symbol: "bolt.fill", style: .clearSecondary, height: 28, hPadding: 11, fontSize: 11.5)
    private let switchResultButton = MultiClearGlassButton(title: "切换至选中节点", symbol: "arrow.right", style: .clearSecondary, height: 34, hPadding: 16, fontSize: 12.5)
    private let undoSwitchButton = MultiClearGlassButton(title: "切回原节点", symbol: "arrow.uturn.backward", style: .clearSecondary, height: 34, hPadding: 12, fontSize: 11.5)
    private let champQuickSwitchButton = MultiClearGlassButton(title: "切换最优", symbol: "bolt.fill", style: .darkEmeraldPill, height: 22, hPadding: 8, fontSize: 10.5)
    private let champRetestButton = MultiClearGlassButton(title: "20M 复测", symbol: "arrow.clockwise", style: .darkEmeraldPill, height: 22, hPadding: 8, fontSize: 10.5)
    private let filterAllButton = MultiClearGlassButton(title: "全部", style: .clearPrimary, height: 24, hPadding: 7.5, fontSize: 11)
    private let filterValidButton = MultiClearGlassButton(title: "仅有效", style: .clearSubtle, height: 24, hPadding: 7.5, fontSize: 11)
    private let filterTestingButton = MultiClearGlassButton(title: "测速中", style: .clearSubtle, height: 24, hPadding: 7.5, fontSize: 11)
    private let filterFailedButton = MultiClearGlassButton(title: "失败", style: .clearSubtle, height: 24, hPadding: 7.5, fontSize: 11)
    private let nodeSearch = NSSearchField()
    private let topNBox = NSComboBox()
    private let selectTopNButton = MultiClearGlassButton(title: "选择前 N 项", style: .clearSecondary, height: 28, hPadding: 7, fontSize: 11)
    private let selectShownButton = MultiClearGlassButton(title: "全选当前", style: .clearSecondary, height: 28, hPadding: 7, fontSize: 11)
    private let clearShownButton = MultiClearGlassButton(title: "清空勾选", style: .clearSubtle, height: 28, hPadding: 7, fontSize: 11)
    private let nodeCount = NSTextField(labelWithString: "已勾选 0 / 0")
    private let emptyStateIconBadge = MultiClearFrostedSurface(style: .clearSecondary, cornerRadius: 20, isCapsule: false)
    private let emptyStateIconView = NSImageView()
    private let emptyStateLabel = NSTextField(labelWithString: "请先勾选订阅源")
    private let emptyStateHintLabel = NSTextField(labelWithString: "")
    private let emptyStatePrimaryButton = MultiClearGlassButton(title: "勾选当前订阅", style: .clearPrimary, height: 28, hPadding: 14, fontSize: 12)
    private let emptyStateSecondaryButton = MultiClearGlassButton(title: "全选全部订阅", style: .clearSecondary, height: 28, hPadding: 14, fontSize: 12)
    private var emptyStateStack = NSStackView()
    private var emptyStateActionMode: Int = 0 // 0=none, 1=selectCurrent, 2=selectAll, 3=refresh, 4=resetFilters, 5=switchToLive
    private var tableCardView: NSView?
    private let advancedDrawerSurface = MultiClearFrostedSurface(style: .frostedCard, cornerRadius: 12, isCapsule: false)
    private var advancedDrawerHeightConstraint: NSLayoutConstraint?
    private var advancedDrawerTopConstraint: NSLayoutConstraint?
    private let recommendDeckSurface = MultiClearFrostedSurface(style: .frostedCard, cornerRadius: 14, isCapsule: false)
    private let recommendTitleLabel = NSTextField(labelWithString: "推荐节点")
    private let recommendSummaryLabel = NSTextField(labelWithString: "0 个节点")
    private let recommendForecastLabel = NSTextField(labelWithString: "")
    private let recommendProbeButton = MultiClearGlassButton(title: "0流量秒测", symbol: "bolt.fill", style: .clearSecondary, height: 26, hPadding: 10, fontSize: 11)
    private let expandTableButton = MultiClearGlassButton(title: "全部节点明细", symbol: "list.bullet", style: .clearSecondary, height: 26, hPadding: 10, fontSize: 11)
    private let collapseTableButton = MultiClearGlassButton(title: "推荐卡片", symbol: "rectangle.grid.1x2", style: .clearSecondary, height: 24, hPadding: 9, fontSize: 11)
    private let recommendCardsStack = NSStackView()
    private let recommendFooterButton = MultiClearGlassButton(title: "展开全部节点明细表", symbol: "chevron.down", style: .clearSubtle, height: 30, hPadding: 14, fontSize: 11.5)
    private var recommendActionTargets: [Int: MultiIdentity] = [:]
    private var recommendHistoryTargets: [Int: TelemetryNodeSummary] = [:]
    private let progressTextLabel = NSTextField(labelWithString: "")
    private let trafficEstimate = NSTextField(labelWithString: "预计最大下载：—（不含 HEAD 请求）")
    private let groupPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let refreshGroupsButton = MultiClearGlassButton(title: "刷新", symbol: "arrow.clockwise", style: .clearSecondary, height: 28, hPadding: 10, fontSize: 11.5)
    private let parallelBox = NSComboBox()
    private let sizePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let modePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let intervalPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let scheduleButton = MultiClearGlassButton(title: "启用定时", style: .clearSecondary, height: 24, hPadding: 10, fontSize: 11)
    private let liveModeButton = MultiClearGlassButton(title: "实时测速", style: .clearPrimary, height: 24, hPadding: 10, fontSize: 11)
    private let historyModeButton = MultiClearGlassButton(title: "长效优选", style: .clearSubtle, height: 24, hPadding: 10, fontSize: 11)
    private let patrolQuotaPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let patrolAutoSwitch = MultiToggleCheckbox(title: "自动切优", fontSize: 11)
    private let patrolButton = MultiClearGlassButton(title: "开启巡检", style: .clearSecondary, height: 22, hPadding: 9, fontSize: 11)
    private let patrolInfoButton = MultiClearGlassButton(title: "", symbol: "questionmark.circle", style: .clearSubtle, height: 20, hPadding: 5, fontSize: 11)
    private var patrolInfoPopover: NSPopover?
    private var shortcutsPopover: NSPopover?
    private let patrolStatusLabel = NSTextField(labelWithString: "今日 0/80 MiB")
    private let healthStatusLabel = NSTextField(labelWithString: "● 活跃探测 待命")
    private let healthStatusPill = MultiClearFrostedSurface(style: .clearSubtle, cornerRadius: 14, isCapsule: true)
    private let historyCountLabel = NSTextField(labelWithString: "0 候选")
    private let historyWin24hButton = MultiClearGlassButton(title: "24小时", style: .clearSubtle, height: 24, hPadding: 8, fontSize: 11)
    private let historyWin7dButton = MultiClearGlassButton(title: "7天", style: .clearPrimary, height: 24, hPadding: 8, fontSize: 11)
    private let historyWin30dButton = MultiClearGlassButton(title: "30天", style: .clearSubtle, height: 24, hPadding: 8, fontSize: 11)
    private let historyWinPeakButton = MultiClearGlassButton(title: "晚高峰", style: .clearSubtle, height: 24, hPadding: 8, fontSize: 11)
    private let historySelectAllButton = MultiClearGlassButton(title: "全选", style: .clearSubtle, height: 24, hPadding: 7.5, fontSize: 11)
    private let historyClearSelectionButton = MultiClearGlassButton(title: "清空", style: .clearSubtle, height: 24, hPadding: 7.5, fontSize: 11)
    private let historySelectedOnlyButton = MultiClearGlassButton(title: "仅已选订阅", style: .clearSecondary, height: 24, hPadding: 9, fontSize: 11)
    private let historySearch = NSSearchField()
    private let clearHistoryButton = MultiClearGlassButton(title: "清空记录", style: .clearDanger, height: 24, hPadding: 9, fontSize: 11)
    private var tableToolbarView: NSView?
    private var historyToolbarView: NSView?
    private let probeButton = MultiClearGlassButton(title: "秒测延迟", symbol: "bolt.fill", style: .clearSecondary, height: 22, hPadding: 10, fontSize: 11)
    private let selectOnlyFilteredButton = MultiClearGlassButton(title: "仅勾筛出", style: .clearPrimary, height: 21, hPadding: 8, fontSize: 10.5)
    private let uncheckDeadButton = MultiClearGlassButton(title: "剔除死节点", style: .clearDanger, height: 21, hPadding: 8, fontSize: 10.5)
    private let regionStripHintLabel = NSTextField(labelWithString: "")
    private let funnelStepperLabel = NSTextField(labelWithString: "")
    private var regionStripView: NSView?
    private var regionStripHeightConstraint: NSLayoutConstraint?
    private var regionStripTopConstraint: NSLayoutConstraint?
    private let regionChipsStack = NSStackView()
    private var activeRegionFilter: TelemetryNodeRegion? = nil
    private var historyRegionFilter: TelemetryNodeRegion? = nil
    private var renderedRegionChipKey: String = ""
    private var probeRunner: MultiBatchProbeRunner?
    private var speedBatchRunner: MultiBatchSpeedRunner?
    private var speedBatchActive: Bool = false
    private var probingActive: Bool = false
    private var probeTotalCount: Int = 0
    private var probeDoneCount: Int = 0
    private var probeAliveCount: Int = 0
    private var funnelUsedStage0: Bool = false
    private var autopilotEventLog = TelemetryAutopilotEventLog(capacity: 20)
    private var champTagLabel: NSTextField?
    private let startButton = MultiClearGlassButton(title: "开始测速", symbol: "play.fill", style: .clearSecondary, height: 28, hPadding: 12, fontSize: 11.5)
    private let stopButton = MultiClearGlassButton(title: "停止", symbol: "stop.fill", style: .clearDanger, height: 30, hPadding: 12, fontSize: 12)
    private let copyButton = MultiClearGlassButton(title: "导出 TSV", symbol: "square.and.arrow.up", style: .clearSecondary, height: 28, hPadding: 11, fontSize: 11.5)
    private let autoSwitch = MultiToggleCheckbox(title: "自动切换最优", fontSize: 11.5)
    private struct MultiCachedNodeTelemetry {
        let measurement: VerifiedMeasurement?
        let state: String
        let stage1Score: Double?
        let probeLatencyMs: Double?
        let probeJitterMs: Double?
        let probeHeadAttempts: Int?
        let probeHeadSuccesses: Int?
        let probeAlive: Bool?
        let probeNodeType: String?
        let testedAt: Date
    }
    private var sessionRowCache: [MultiIdentity: MultiCachedNodeTelemetry] = [:]
    private var sessionEndpointCache: [String: MultiCachedNodeTelemetry] = [:]
    private var currentDedup: MultiDedupResult = .empty
    private var isApplyingPresetOverride: Bool = false
    private var lastHealthDelayMs: Double?
    private var postSwitchVerifyGen: UInt64 = 0
    private static let prefDedupEnabledKey = "clash.multi.pref.dedupEnabled"
    private static let prefSpeedPresetKey = "clash.multi.pref.speedPreset"
    private static let prefShowFullTableKey = "clash.multi.pref.showFullTable"
    private static let prefAdvancedDrawerKey = "clash.multi.pref.advancedDrawer"
    private var dedupEnabled: Bool = {
#if MULTI_UI_TEST
        return false
#else
        if UserDefaults.standard.object(forKey: "clash.multi.pref.dedupEnabled") == nil { return true }
        return UserDefaults.standard.bool(forKey: "clash.multi.pref.dedupEnabled")
#endif
    }()
    private var speedPreset: MultiSpeedPreset = {
#if MULTI_UI_TEST
        return .balanced
#else
        if UserDefaults.standard.object(forKey: "clash.multi.pref.speedPreset") == nil { return .balanced }
        return MultiSpeedPreset(rawValue: UserDefaults.standard.integer(forKey: "clash.multi.pref.speedPreset")) ?? .balanced
#endif
    }()
    private var showFullNodeTable: Bool = {
#if MULTI_UI_TEST
        return true
#else
        if UserDefaults.standard.object(forKey: "clash.multi.pref.showFullTable") == nil { return false }
        return UserDefaults.standard.bool(forKey: "clash.multi.pref.showFullTable")
#endif
    }()
    private var advancedDrawerExpanded: Bool = {
#if MULTI_UI_TEST
        return true
#else
        if UserDefaults.standard.object(forKey: "clash.multi.pref.advancedDrawer") == nil { return false }
        return UserDefaults.standard.bool(forKey: "clash.multi.pref.advancedDrawer")
#endif
    }()
    private let status = NSTextField(wrappingLabelWithString: "请选择订阅。启动应用不会自动测速。")
    private let scheduleStatus = NSTextField(labelWithString: "定时未启用 · 支持托盘后台")
    private let trayMinimizeButton = MultiToggleCheckbox(title: "关窗进托盘", fontSize: 11)
    private let hideToTrayButton = MultiClearGlassButton(title: "托盘后台", symbol: "menubar.dock.rectangle", style: .clearSecondary, height: 30, hPadding: 10, fontSize: 11.5)
    private static let minimizeToTrayDefaultsKey = "clash.multi.minimizeToTrayOnClose"
    private var minimizeToTrayOnClose: Bool = {
#if MULTI_UI_TEST
        return false
#else
        if UserDefaults.standard.object(forKey: "clash.multi.minimizeToTrayOnClose") == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: "clash.multi.minimizeToTrayOnClose")
#endif
    }()
    private var isHiddenInTray = false
    private var statusItem: NSStatusItem?
    private let trayMenu = NSMenu()
    private let trayStatusItem = NSMenuItem(title: "状态：待命就绪", action: nil, keyEquivalent: "")
    private let trayHeroItem = NSMenuItem(title: "最优：—", action: nil, keyEquivalent: "")
    private let trayDetailItem = NSMenuItem(title: "● 活跃探测 待命", action: nil, keyEquivalent: "")
    private let trayToggleWindowItem = NSMenuItem(title: "隐藏到托盘", action: #selector(toggleMainWindowFromTray(_:)), keyEquivalent: "")
    private let trayMinimizeItem = NSMenuItem(title: "关闭窗口时最小化到托盘", action: #selector(toggleMinimizeToTrayOnClose(_:)), keyEquivalent: "")
    private let trayStopRunItem = NSMenuItem(title: "停止当前测速", action: #selector(stopFromTray(_:)), keyEquivalent: "")
    private let trayStopScheduleItem = NSMenuItem(title: "停止定时测速", action: #selector(stopScheduleFromTray(_:)), keyEquivalent: "")
    private let trayStopPatrolItem = NSMenuItem(title: "停止智能巡检", action: #selector(stopPatrolFromTray(_:)), keyEquivalent: "")
    private let trayProbeItem = NSMenuItem(title: "⚡ 0流量秒测延迟", action: #selector(probeFromTray(_:)), keyEquivalent: "")
    private let trayHealthProbeItem = NSMenuItem(title: "探测当前活跃节点延迟", action: #selector(manualHealthProbePressed(_:)), keyEquivalent: "")
    private let trayUndoSwitchItem = NSMenuItem(title: "切回原节点", action: #selector(undoLastSwitch(_:)), keyEquivalent: "")
    private let trayQuickSwitchMenuItem = NSMenuItem(title: "快速切换 Top 3", action: nil, keyEquivalent: "")
    private let trayQuickSwitchSubmenu = NSMenu(title: "快速切换 Top 3")
    private let trayQuitItem = NSMenuItem(title: "退出应用", action: #selector(quitAppFromTray(_:)), keyEquivalent: "q")
    private let subPillsStack = NSStackView()
    private let champCardView = MultiChampionCardView()
    private let bottomDockSurface = MultiClearFrostedSurface(style: .frostedDock, cornerRadius: 27, isCapsule: true)
    private let progressView = MultiProgressView()
    private let champScoreLabel = NSTextField(labelWithString: "—")
    private let champNodeLabel = NSTextField(labelWithString: "等待测速或选择节点")
    private let champSubLabel = NSTextField(labelWithString: "请选择订阅并运行多订阅基准测速")
    private let champSpeedLabel = NSTextField(labelWithString: "—")
    private let champSpeedUnitLabel = NSTextField(labelWithString: "MiB/s")
    private let champMetaLabel = NSTextField(labelWithString: "延迟 —  ·  抖动 —  ·  丢包 —")
    private let champReadyLabel = NSTextField(labelWithString: "● 待命就绪")
    private let champSparkline = MultiSparklineView()
    private var uiMotionTimer: Timer?
    private var testingMotionTimer: Timer?
    private var feedbackTimer: Timer?
    private var testingMotionPhase: CGFloat = 0
    private var liveProgressByIdentity: [MultiIdentity: MultiLiveProgress] = [:]
    private var liveSpeedSamples: [MultiIdentity: [CGFloat]] = [:]
    private var completedSpeedSamples: [MultiIdentity: [CGFloat]] = [:]
    private let champTelemetryStrip = MultiTelemetryStripView()
    private let champReadyPillSurface = MultiClearFrostedSurface(style: .darkEmeraldPill, cornerRadius: 11, isCapsule: true)
    private let rowMenu = NSMenu(title: "节点操作")
    private var rowMenuSwitchItem = NSMenuItem()
    private var rowMenuProbeItem = NSMenuItem()
    private var rowMenuRetestItem = NSMenuItem()
    private var rowMenuCheckOnlyItem = NSMenuItem()
    private var rowMenuFilterProfileItem = NSMenuItem()
    private var rowMenuFilterRegionItem = NSMenuItem()
    private var rowMenuJumpLiveItem = NSMenuItem()
    private var rowMenuCopyNameItem = NSMenuItem()
    private var rowMenuCopySummaryItem = NSMenuItem()
    private var pendingRetestRestore: (selection: Set<MultiIdentity>?, parallel: String, modeIndex: Int, sizeIndex: Int)?
    private var isRestoringPreferences = false
    private static let prefParallelKey = "clash.multi.pref.parallel"
    private static let prefSizeIndexKey = "clash.multi.pref.sizeIndex"
    private static let prefModeIndexKey = "clash.multi.pref.modeIndex"
    private static let prefIntervalIndexKey = "clash.multi.pref.intervalIndex"
    private static let prefPatrolQuotaIndexKey = "clash.multi.pref.patrolQuotaIndex"
    private static let prefPatrolAutoSwitchKey = "clash.multi.pref.patrolAutoSwitch"
    private static let prefTopNKey = "clash.multi.pref.topN"
    private var lastLiveStatusUpdateAt: TimeInterval = 0
    private var displayOptionsObserver: NSObjectProtocol?
    private var statusFilter: MultiRowStatusFilter = .all
    private var sortColumnIdentifier: String?
    private var sortColumnAscending: Bool = false
    private var reloadingVisibleRows: Bool = false
    private var cascadeHighlightedIdentities = Set<MultiIdentity>()
    private var recentlyScoredIdentities = Set<MultiIdentity>()
    private var funnelStage: Int = 0 // 0 = normal, 1 = quick screening, 2 = Top-N pressure test
    private var funnelPromotedSelection: Set<MultiIdentity>?
    private var lastUndoSwitchChoice: MultiPickerChoice?
    private var lastUndoTargetNodeName: String?
    private var crossProfileReadyDetected = false
    private var targetChampSpeed: Double = 0
    private var targetChampScore: Double = 0
    private var dockConfirmedUntil: Date?
    private var registry: [ProfileOption] = []
    private var selected = Set<Data>()
#if MULTI_UI_TEST
    private var hasAppliedInitialProfileSelection = true
#else
    private var hasAppliedInitialProfileSelection = false
#endif
    private var tunEnabled = false
    private let tunNoticeBanner = MultiClearFrostedSurface(style: .warningBanner, cornerRadius: 10, isCapsule: false)
    private let tunNoticeLabel = NSTextField(labelWithString: "检测到 Clash Verge 已开启 TUN 模式，可能影响测速准确率；建议先手动关闭 TUN，测速结束后再恢复（不阻断本次测速）。")
    private var tunBannerHeightConstraint: NSLayoutConstraint?
    private var tunBannerTopConstraint: NSLayoutConstraint?
    // The checked identities are bound to their immutable, revalidated preview.
    private var nodeSelection: Set<MultiIdentity>?
    private var previewGeneration: UInt64 = 0
    private var selectionPreview: MultiPreparedBatch? { didSet { previewGeneration &+= 1 } }
    private var previewFailureReason: String?
    private var renderedPillKeys: [(id: Data, name: String, isCurrent: Bool)] = []
    private var rows: [MultiRow] = []
    private var visibleRows: [Int] = []
    private var runIdentities = Set<MultiIdentity>()
    private var runJobIdentity: [Int: MultiIdentity] = [:]
    private var groupContext: MultiGroupContext?
    private var groupGeneration: UInt64 = 0
    private var groupRefreshInFlight = false
    private var requestedSwitchCapture: MultiSwitchCapture?
    private var currentBatch: MultiPreparedBatch?
    private var armedBatch: MultiPreparedBatch?
    private var runner: MultiBatchRunner?
    private let launchChecks = MultiSerialValidationQueue()
    private var launchCheckAuthorization: MultiSwitchAuthorization?
    private var launchCheckFailure: String?
    private var busy = false
    private var displayedBusyState = false
    private var closed = false
    private var activeToken: TestSchedule.RunToken?
    private var activeRunKind: MultiActiveRunKind = .none
    private var currentRunSource: TelemetrySampleSource = .manual
    private var armedSwitch: MultiSwitchCapture?
    private var runCapture: MultiSwitchCapture?
    private var runScheduled = false
    private var viewMode: MultiWorkbenchViewMode = .live
    private var historyWindow: TelemetryWindow = .days7
    private var historySelectedOnly = false
    private var historySummaries: [TelemetryNodeSummary] = []
    private var historyVisibleIndices: [Int] = []
    private var historySelection = Set<TelemetryIdentity>()
    private var historySortColumn: String?
    private var historySortAscending = false
    private var historyRefreshGeneration: UInt64 = 0
    private var clearHistoryConfirmDeadline: Date?
    private var clearHistoryConfirmTimer: Timer?
    private var patrolArmedBatch: MultiPreparedBatch?
    private var cachedPatrolBytesToday: Int = 0
    private var cachedPatrolQuotaDay: Date = Calendar.current.startOfDay(for: Date())
    private var patrolLastSummaryText: String = ""
    private var lastAutopilotSwitchAt: TimeInterval?
    private var lastFailoverSwitchAt: TimeInterval?
    private var failoverInFlight = false
    private var healthProbeTimer: Timer?
    private var healthProbeInFlight = false
    private var healthProbeStatusText: String = "● 活跃探测 待命"
    private var healthProbeStatusColor: NSColor = MultiPalette.muted
    private let patrolQuotaBytesValues = [50 * 1_048_576, 80 * 1_048_576, 150 * 1_048_576, 300 * 1_048_576]
    private let patrolMaxNodesPerTickValues = [4, 5, 6, 8]
    private let patrolQuotaLabels = ["50 MiB/天", "80 MiB/天", "150 MiB/天", "300 MiB/天"]
    private var runSwitchRequested = false
    private var cancelled = false
    private var runFailure = false
    private var applying = false
    private var switchingProfile = false
    private var runtimeSwitchGeneration: UInt64 = 0
    private var activeSwitchRequestID: UUID?
    private var manualSwitchDisarmedSchedule = false
    private var switchOutcomeUnknown = false
    private var pendingWinner: MultiPendingWinner?
    private var pendingManual: MultiPickerChoice?
    private var switchCoordinator: AssistedSwitchCoordinator?
    private var switchAuthorization: MultiSwitchAuthorization?
#if !MULTI_UI_TEST
    private let runtimeInjector = ClashRuntimeInjector.shared
#endif
    private let sizeValues = [256 * 1024, 512 * 1024, 1 * 1_048_576, 2 * 1_048_576,
                              3 * 1_048_576, 5 * 1_048_576, 20 * 1_048_576, 50 * 1_048_576]
    private let sizeLabels = ["256 KiB", "512 KiB", "1 MiB", "2 MiB", "3 MiB", "5 MiB", "20 MiB", "50 MiB"]
    private let intervals: [TimeInterval] = [900, 1800, 3600, 7200, 21600, 43200, 86400]
    private let minimumWindowContentSize = NSSize(width: 1080, height: 700)
    private let preferredWindowContentSize = NSSize(width: 1240, height: 800)

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildWindow()
#if !MULTI_UI_TEST
        setupAppMenu()
        setupStatusBarItem()
#endif
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
#if !MULTI_UI_TEST
        reconnectRuntimeBridgeSilently()
#endif
        refresh(nil)
        cachedPatrolBytesToday = telemetryStore.patrolBytesUsedToday()
        updatePatrolStatusText()
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.pollSchedule()
            self?.pollPatrolSchedule()
        }
#if !MULTI_UI_TEST
        healthProbeTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.tickPassiveHealthProbe()
        }
#endif
        // Countdown and bridge state need only a one-second cadence. Animation
        // is finite and runs only while an actual value is changing.
        uiMotionTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tickUIMotion() }
        displayOptionsObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            (self.window.contentView as? MultiClearAmbientCanvas)?.invalidateAppearance()
            if MultiPalette.reducesMotion {
                self.stopTestingMotionTimer()
                self.feedbackTimer?.invalidate(); self.feedbackTimer = nil
                self.champCardView.crownPulseIntensity = 0
                self.progressView.finishMotion()
                self.updateVisibleTestingCells()
            } else if self.busy && self.currentBatch != nil {
                self.startTestingMotionTimerIfNeeded()
            }
        }
    }
    private var isMainWindowVisible: Bool {
        window != nil && window.isVisible && !isHiddenInTray
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !minimizeToTrayOnClose
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if busy {
            if isHiddenInTray || !window.isVisible { showMainWindow() }
            requestStopBeforeClose()
            return .terminateCancel
        }
        closeApp()
        return .terminateNow
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if minimizeToTrayOnClose {
            hideMainWindowToTray()
            return false
        }
        if busy { requestStopBeforeClose(); return false }
        return true
    }
    private func setupAppMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu(title: "Clash 多订阅测速助手")
        let hideTrayMenuItem = NSMenuItem(title: "隐藏到托盘", action: #selector(hideToTrayPressed(_:)), keyEquivalent: "h")
        hideTrayMenuItem.target = self
        appMenu.addItem(hideTrayMenuItem)
        appMenu.addItem(NSMenuItem.separator())
        let quitMenuItem = NSMenuItem(title: "退出 Clash 多订阅测速助手", action: #selector(quitAppFromTray(_:)), keyEquivalent: "q")
        quitMenuItem.target = self
        appMenu.addItem(quitMenuItem)
        appMenuItem.submenu = appMenu

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(NSMenuItem.separator())
        let findItem = NSMenuItem(title: "查找节点", action: #selector(focusSearchField(_:)), keyEquivalent: "f")
        findItem.target = self
        editMenu.addItem(findItem)
        let refreshItem = NSMenuItem(title: "刷新订阅", action: #selector(refreshShortcut(_:)), keyEquivalent: "r")
        refreshItem.target = self
        editMenu.addItem(refreshItem)
        editMenuItem.submenu = editMenu

        let actionMenuItem = NSMenuItem()
        mainMenu.addItem(actionMenuItem)
        let actionMenu = NSMenu(title: "操作")
        let startMenuItem = NSMenuItem(title: "开始测速", action: #selector(startManual(_:)), keyEquivalent: "\r")
        startMenuItem.keyEquivalentModifierMask = [.command]
        startMenuItem.target = self
        actionMenu.addItem(startMenuItem)
        let probeMenuItem = NSMenuItem(title: "秒测延迟（0 流量）", action: #selector(startInstantProbe(_:)), keyEquivalent: "P")
        probeMenuItem.target = self
        actionMenu.addItem(probeMenuItem)
        let funnelMenuItem = NSMenuItem(title: "智能优选（漏斗）", action: #selector(startFunnelTest(_:)), keyEquivalent: "L")
        funnelMenuItem.target = self
        actionMenu.addItem(funnelMenuItem)
        let stopMenuItem = NSMenuItem(title: "停止当前任务", action: #selector(stop(_:)), keyEquivalent: ".")
        stopMenuItem.target = self
        actionMenu.addItem(stopMenuItem)
        actionMenu.addItem(NSMenuItem.separator())
        let jumpActiveItem = NSMenuItem(title: "定位当前使用节点", action: #selector(jumpToActiveClashNode(_:)), keyEquivalent: "j")
        jumpActiveItem.target = self
        actionMenu.addItem(jumpActiveItem)
        let exportFileMenuItem = NSMenuItem(title: "导出 TSV 文件…", action: #selector(exportTSVFile(_:)), keyEquivalent: "E")
        exportFileMenuItem.target = self
        actionMenu.addItem(exportFileMenuItem)
        let exportMenuItem = NSMenuItem(title: "复制 TSV 到剪贴板", action: #selector(copyResults(_:)), keyEquivalent: "C")
        exportMenuItem.target = self
        actionMenu.addItem(exportMenuItem)
        actionMenu.addItem(NSMenuItem.separator())
        let liveViewItem = NSMenuItem(title: "实时测速", action: #selector(switchToLiveShortcut(_:)), keyEquivalent: "1")
        liveViewItem.target = self
        actionMenu.addItem(liveViewItem)
        let historyViewItem = NSMenuItem(title: "长效优选", action: #selector(switchToHistoryShortcut(_:)), keyEquivalent: "2")
        historyViewItem.target = self
        actionMenu.addItem(historyViewItem)
        actionMenuItem.submenu = actionMenu

        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(NSMenuItem.separator())
        let shortcutsItem = NSMenuItem(title: "快捷键速查", action: #selector(toggleShortcutsPopover(_:)), keyEquivalent: "/")
        shortcutsItem.target = self
        windowMenu.addItem(shortcutsItem)
        windowMenuItem.submenu = windowMenu
        NSApp.mainMenu = mainMenu
    }
    private func setupTrayMenu() {
        trayMenu.removeAllItems()
        trayMenu.autoenablesItems = false
        trayQuickSwitchSubmenu.autoenablesItems = false
        trayMenu.delegate = self
        trayStatusItem.isEnabled = false
        trayHeroItem.isEnabled = false
        trayHeroItem.isHidden = true
        trayDetailItem.isEnabled = false
        for item in [trayToggleWindowItem, trayMinimizeItem, trayProbeItem, trayHealthProbeItem, trayUndoSwitchItem,
                     trayStopRunItem, trayStopScheduleItem, trayStopPatrolItem, trayQuitItem] {
            item.target = self
        }
        trayUndoSwitchItem.isHidden = true
        trayQuickSwitchMenuItem.submenu = trayQuickSwitchSubmenu
        trayMenu.addItem(trayStatusItem)
        trayMenu.addItem(trayHeroItem)
        trayMenu.addItem(trayDetailItem)
        trayMenu.addItem(NSMenuItem.separator())
        trayMenu.addItem(trayQuickSwitchMenuItem)
        trayMenu.addItem(trayUndoSwitchItem)
        trayMenu.addItem(trayProbeItem)
        trayMenu.addItem(trayHealthProbeItem)
        trayMenu.addItem(NSMenuItem.separator())
        trayMenu.addItem(trayToggleWindowItem)
        trayMenu.addItem(trayMinimizeItem)
        trayMenu.addItem(NSMenuItem.separator())
        trayMenu.addItem(trayStopRunItem)
        trayMenu.addItem(trayStopScheduleItem)
        trayMenu.addItem(trayStopPatrolItem)
        trayMenu.addItem(NSMenuItem.separator())
        trayMenu.addItem(trayQuitItem)
        updateTrayMenu()
    }
    private func setupStatusBarItem() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            if let symbol = NSImage(systemSymbolName: "waveform.path", accessibilityDescription: "Clash 多订阅测速助手") {
                let cfg = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .semibold)
                let img = symbol.withSymbolConfiguration(cfg) ?? symbol
                img.isTemplate = true
                button.image = img
            } else {
                button.title = "⚡"
            }
            button.toolTip = "Clash 多订阅测速助手"
        }
        item.menu = trayMenu
        statusItem = item
        updateTrayMenu()
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === trayMenu { updateTrayMenu(); return }
        if menu === rowMenu { updateRowContextMenu() }
    }
    private func setMinimizeToTrayOnClose(_ enabled: Bool) {
        minimizeToTrayOnClose = enabled
#if !MULTI_UI_TEST
        UserDefaults.standard.set(enabled, forKey: Self.minimizeToTrayDefaultsKey)
#endif
        trayMinimizeButton.state = enabled ? .on : .off
        updateTrayMenu()
    }
    private func hideMainWindowToTray() {
        guard !closed, window != nil else { return }
        isHiddenInTray = true
        window.orderOut(nil)
#if !MULTI_UI_TEST
        NSApp.setActivationPolicy(.accessory)
#endif
        updateTrayMenu()
    }
    private func showMainWindow() {
        guard !closed, window != nil else { return }
        isHiddenInTray = false
#if !MULTI_UI_TEST
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
#endif
        window.makeKeyAndOrderFront(nil)
#if !MULTI_UI_TEST
        NSApp.activate(ignoringOtherApps: true)
        reconnectRuntimeBridgeSilently()
#endif
        updateTrayMenu()
    }
    @objc private func hideToTrayPressed(_ sender: Any?) {
        hideMainWindowToTray()
    }
    @objc private func toggleMainWindowFromTray(_ sender: Any?) {
        if isMainWindowVisible { hideMainWindowToTray() } else { showMainWindow() }
    }
    @objc private func toggleMinimizeToTrayOnClose(_ sender: Any?) {
        if (sender as? NSButton) === trayMinimizeButton {
            setMinimizeToTrayOnClose(trayMinimizeButton.state == .on)
        } else {
            setMinimizeToTrayOnClose(!minimizeToTrayOnClose)
        }
    }
    @objc private func stopFromTray(_ sender: Any?) {
        if busy { stop(nil) }
        updateTrayMenu()
    }
    @objc private func stopScheduleFromTray(_ sender: Any?) {
        if schedule.isArmed {
            disarm("已从托盘停止定时测速。")
            updateControls()
        }
    }
    @objc private func stopPatrolFromTray(_ sender: Any?) {
        if patrolSchedule.isArmed {
            disarmPatrol("已从托盘停止智能巡检。")
            updateControls()
        }
    }
    @objc private func probeFromTray(_ sender: Any?) {
        guard !busy, !groupRefreshInFlight, !closed, selectionPreview != nil else { return }
        startInstantProbe(sender)
    }
    @objc private func quickSwitchFromTray(_ sender: NSMenuItem) {
        guard !busy, !groupRefreshInFlight, !closed, !switchOutcomeUnknown,
              let targetID = sender.representedObject as? MultiIdentity,
              let batch = selectionPreview,
              let row = rows.first(where: { $0.identity == targetID }),
              let profile = batch.profiles.first(where: { $0.option.id == row.identity.profile }),
              profile.names.contains(where: { multiBytesEqual($0, row.nodeName) }) else { return }
        manualSwitchDisarmedSchedule = false
        beginManualSwitch(MultiPickerChoice(profile: profile, node: row.nodeName))
    }
    @objc private func quitAppFromTray(_ sender: Any?) {
        if busy {
            showMainWindow()
            requestStopBeforeClose()
            return
        }
        closeApp()
#if !MULTI_UI_TEST
        NSApp.terminate(nil)
#endif
    }
    private func updateTrayMenu() {
        let stateLine: String
        if switchingProfile {
            stateLine = "状态：正在热切换订阅…"
        } else if applying {
            stateLine = "状态：正在应用节点切换…"
        } else if probingActive && probeTotalCount > 0 {
            stateLine = "状态：0流量秒扫中（\(probeDoneCount)/\(probeTotalCount) · 活 \(probeAliveCount)）"
        } else if busy {
            let total = max(runIdentities.count, currentBatch?.jobCount ?? 0)
            let done = rows.filter { runIdentities.contains($0.identity) && ($0.state == "有效" || $0.state == "无效") }.count
            let pct = Int(round(progressView.fraction * 100))
            stateLine = total > 0 ? "状态：测速中（\(done)/\(total) · \(pct)%）" : "状态：测速中…"
        } else if patrolSchedule.isArmed {
            stateLine = isHiddenInTray ? "状态：智能巡检后台运行中" : "状态：智能巡检已启用"
        } else if schedule.isArmed {
            stateLine = isHiddenInTray ? "状态：定时测速后台运行中" : "状态：定时测速已启用"
        } else {
            stateLine = isHiddenInTray ? "状态：托盘后台待命" : "状态：待命就绪"
        }
        trayStatusItem.title = stateLine
        if let best = multiRank(rows).first(where: { $0.eligibleScore != nil }), let m = best.measurement, let score = best.eligibleScore {
            let cleanName = multiDisplayNodeName(best.nodeName)
            let shortName = cleanName.count > 22 ? String(cleanName.prefix(22)) + "…" : cleanName
            trayHeroItem.title = String(format: "最优：%@ · %.1f MiB/s (%.1f)", shortName, m.downloadBytesPerSecond / 1_048_576, score)
            trayHeroItem.isHidden = false
        } else if let bestProbed = multiRank(rows).first(where: { $0.probeAlive == true && $0.probeLatencyMs != nil && multiAutomaticNodeIsCandidate($0.nodeName) }),
                  let lat = bestProbed.probeLatencyMs {
            let cleanName = multiDisplayNodeName(bestProbed.nodeName)
            let shortName = cleanName.count > 22 ? String(cleanName.prefix(22)) + "…" : cleanName
            trayHeroItem.title = String(format: "探活最快：%@ · %.0f ms", shortName, lat)
            trayHeroItem.isHidden = false
        } else {
            trayHeroItem.isHidden = true
        }
        let quotaMiB = currentPatrolQuotaBytes / 1_048_576
        let usedMiB = Int(ceil(Double(cachedPatrolBytesToday) / 1_048_576.0))
        trayDetailItem.title = "\(healthProbeStatusText) · 巡检 \(usedMiB)/\(quotaMiB) MiB"
        trayToggleWindowItem.title = isMainWindowVisible ? "隐藏到托盘" : "显示主窗口"
        trayMinimizeItem.state = minimizeToTrayOnClose ? .on : .off
        trayMinimizeButton.state = minimizeToTrayOnClose ? .on : .off
        trayProbeItem.isEnabled = !busy && !groupRefreshInFlight && selectionPreview != nil && !rows.isEmpty
        trayHealthProbeItem.isEnabled = !busy && !groupRefreshInFlight && groupContext != nil
        if let undo = lastUndoSwitchChoice {
            let cleanUndo = multiDisplayNodeName(undo.node)
            let shortUndo = cleanUndo.count > 16 ? String(cleanUndo.prefix(16)) + "…" : cleanUndo
            trayUndoSwitchItem.title = "切回原节点（\(shortUndo)）"
            trayUndoSwitchItem.isHidden = false
            trayUndoSwitchItem.isEnabled = !busy && !groupRefreshInFlight && !switchOutcomeUnknown
        } else {
            trayUndoSwitchItem.isHidden = true
            trayUndoSwitchItem.isEnabled = false
        }
        trayQuickSwitchSubmenu.removeAllItems()
        let activeID = activeClashNodeIdentity()
        let topCandidates = multiRank(rows).filter {
            multiAutomaticNodeIsCandidate($0.nodeName) && ($0.eligibleScore != nil || ($0.probeAlive == true && $0.probeLatencyMs != nil))
        }.prefix(3)
        let canSwitchFromTray = !busy && !groupRefreshInFlight && !switchOutcomeUnknown && selectionPreview != nil
        if topCandidates.isEmpty {
            let emptyItem = NSMenuItem(title: "暂无测速/秒扫候选", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            trayQuickSwitchSubmenu.addItem(emptyItem)
            trayQuickSwitchMenuItem.isEnabled = false
        } else {
            for candidate in topCandidates {
                let cleanName = multiDisplayNodeName(candidate.nodeName)
                let shortName = cleanName.count > 22 ? String(cleanName.prefix(22)) + "…" : cleanName
                let metric: String
                if let m = candidate.measurement, let score = candidate.eligibleScore {
                    metric = String(format: "%.1f MiB/s (%.0f分)", m.downloadBytesPerSecond / 1_048_576, score)
                } else if let lat = candidate.probeLatencyMs {
                    metric = String(format: "%.0f ms", lat)
                } else {
                    metric = ""
                }
                let item = NSMenuItem(title: "\(shortName)  ·  \(metric)", action: #selector(quickSwitchFromTray(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = candidate.identity
                let isActive = (activeID == candidate.identity)
                item.state = isActive ? .on : .off
                item.isEnabled = canSwitchFromTray && !isActive
                trayQuickSwitchSubmenu.addItem(item)
            }
            trayQuickSwitchMenuItem.isEnabled = true
        }
        trayStopRunItem.isEnabled = busy && !cancelled
        trayStopScheduleItem.isEnabled = schedule.isArmed
        trayStopPatrolItem.isEnabled = patrolSchedule.isArmed
        statusItem?.button?.toolTip = "Clash 多订阅测速助手 — \(stateLine)"
    }
    private func requestStopBeforeClose() {
        // Revocation affects checks not yet passed; it cannot retract a commit.
        switchAuthorization?.revoke(); cancelled = true; pendingWinner = nil; pendingManual = nil
        if switchingProfile {
            runtimeSwitchGeneration &+= 1
            if let req = activeSwitchRequestID {
                activeSwitchRequestID = nil
#if !MULTI_UI_TEST
                runtimeInjector.cancelSwitch(req)
#endif
            }
            switchingProfile = false
            busy = false
        }
        disarm(); disarmPatrol(); cancelLaunchChecks(); runner?.cancel(); probeRunner?.cancel(); stopButton.isEnabled = false
        // Cancelling a scheduled batch can synchronously invoke finished/abort.
        // In that case the window stays open but is already ready to close.
        status.stringValue = !busy ? "本次操作已停止；可再次关闭窗口。" : applying ? "正在撤销切换授权；已通过最终检查的请求仍可能发送或已发出，请等待结果后关闭。" : "正在停止操作；请等待结束后关闭窗口。"
    }
    func windowWillClose(_ notification: Notification) { closeApp() }
    func windowDidResize(_ notification: Notification) {
        guard let window else { return }
        defer { updateCompactLayout() }
        let minimumFrame = window.frameRect(forContentRect: NSRect(origin: .zero, size: minimumWindowContentSize)).size
        guard window.frame.width < minimumFrame.width || window.frame.height < minimumFrame.height else { return }
        window.setContentSize(minimumWindowContentSize)
    }
    private func updateCompactLayout() {
        // The optional explanation moves to the timer button's help at narrow
        // widths, rather than leaving a clipped character beside the controls.
        let narrow = (window.contentView?.bounds.width ?? 1240) < 1180
        scheduleStatus.isHidden = narrow
        patrolStatusLabel.isHidden = false
        updatePatrolStatusText()
        scheduleButton.toolTip = scheduleStatus.toolTip ?? scheduleStatus.stringValue
    }
    func applicationWillTerminate(_ notification: Notification) { closeApp() }
    private func closeApp() {
        guard !closed else { return }
        closed = true; patrolInfoPopover?.close(); patrolInfoPopover = nil; shortcutsPopover?.close(); shortcutsPopover = nil; timer?.invalidate(); timer = nil; uiMotionTimer?.invalidate(); uiMotionTimer = nil
        healthProbeTimer?.invalidate(); healthProbeTimer = nil
        clearHistoryConfirmTimer?.invalidate(); clearHistoryConfirmTimer = nil
        stopTestingMotionTimer()
        feedbackTimer?.invalidate(); feedbackTimer = nil
        if let observer = displayOptionsObserver { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        displayOptionsObserver = nil
#if !MULTI_UI_TEST
        runtimeInjector.stop()
#endif
        schedule.disarm(); armedBatch = nil; patrolSchedule.disarm(); patrolArmedBatch = nil; switchAuthorization?.revoke()
        cancelLaunchChecks(); runner?.cancel(); probeRunner?.cancel(); probeRunner = nil; probingActive = false
        speedBatchRunner?.cancel(); speedBatchRunner = nil; speedBatchActive = false
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
    }
#if !MULTI_UI_TEST
    private func runtimeBridgeDidAttach() {
        guard !closed else { return }
        // Do not overwrite an active measurement or switch status. Once the
        // catalogue is loaded, however, a bridge attach is also the signal to
        // recover a controller refresh that may have raced Clash startup.
        guard !busy else { return }
        guard selectionPreview != nil else {
            status.stringValue = "Clash Verge 运行时补丁已连接；请选择订阅。"
            return
        }
        if !groupRefreshInFlight && groupContext == nil {
            status.stringValue = "Clash Verge 运行时补丁已连接；正在恢复策略组连接…"
            refreshGroups(nil)
            return
        }
        if status.stringValue.contains("辅助功能") || status.stringValue.contains("运行时补丁未连接") || status.stringValue.contains("运行时切换失败") {
            status.stringValue = "Clash Verge 运行时补丁已连接；现在可执行跨订阅切换。"
        }
    }

    private func reconnectRuntimeBridgeSilently() {
        guard !closed, !busy, runtimeInjector.currentState != .injecting else { return }
        runtimeInjector.reconnectSilently { [weak self] result in
            DispatchQueue.main.async {
                guard let self, !self.closed else { return }
                if case .success(true) = result {
                    self.runtimeBridgeDidAttach()
                }
                // No bridge is normal at launch. A real switch owns bootstrap
                // and permission feedback; focusing this window must stay quiet.
                self.updateControls()
            }
        }
    }
#endif
    private func label(_ text: String, size: CGFloat = 13, weight: NSFont.Weight = .regular,
                       color: NSColor = MultiPalette.text, monospacedDigits: Bool = false) -> NSTextField {
        let v = NSTextField(labelWithString: text)
        v.font = monospacedDigits ? .monospacedDigitSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
        v.textColor = color
        return v
    }
    private func symbolIcon(_ name: String, color: NSColor = MultiPalette.muted, size: CGFloat = 13) -> NSImageView {
        let view = NSImageView()
        if let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: size, weight: .semibold)
            view.image = image.withSymbolConfiguration(config)
        }
        view.contentTintColor = color
        view.setAccessibilityElement(false)
        view.setContentHuggingPriority(.required, for: .horizontal)
        return view
    }
    private func styleButton(_ button: NSButton, symbol: String? = nil, prominent: Bool = false,
                             tint: NSColor? = nil, small: Bool = false, recessed: Bool = false) {
        button.bezelStyle = recessed ? .recessed : .rounded
        if recessed { button.showsBorderOnlyWhileMouseInside = true }
        button.controlSize = small ? .small : .regular
        button.font = .systemFont(ofSize: small ? 11.5 : 12.5, weight: prominent ? .semibold : .medium)
        if let symbol = symbol, let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: small ? 10 : 11.5, weight: .semibold)
            button.image = image.withSymbolConfiguration(config)
            button.imagePosition = .imageLeading
        }
        if let tint = tint {
            button.contentTintColor = tint
        }
    }
    private func cardBox(padding: NSEdgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12),
                         fill: NSColor = MultiPalette.panel,
                         fillAlpha: CGFloat = 0.78,
                         spacing: CGFloat = 8) -> (NSView, NSStackView) {
        let box = MultiSurfaceView(fill: fill, fillAlpha: fillAlpha, border: MultiPalette.divider,
                                   borderAlpha: 1.0, cornerRadius: 10, borderWidth: 1)
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: padding.left),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -padding.right),
            stack.topAnchor.constraint(equalTo: box.topAnchor, constant: padding.top),
            stack.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -padding.bottom)
        ])
        return (box, stack)
    }
    private func pillBadge(_ view: NSView, fill: NSColor = MultiPalette.elevated,
                           fillAlpha: CGFloat = 1.0,
                           cornerRadius: CGFloat = 8, hPad: CGFloat = 8, vPad: CGFloat = 3) -> NSView {
        let box = MultiSurfaceView(fill: fill, fillAlpha: fillAlpha, border: nil,
                                   borderAlpha: 0, cornerRadius: cornerRadius, borderWidth: 0)
        view.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: hPad),
            view.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -hPad),
            view.topAnchor.constraint(equalTo: box.topAnchor, constant: vPad),
            view.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -vPad)
        ])
        return box
    }
    private func divider(vertical: Bool = false) -> NSView {
        let line = MultiSurfaceView(fill: MultiPalette.divider, fillAlpha: 1.0, border: nil,
                                    borderAlpha: 0, cornerRadius: 0, borderWidth: 0)
        if vertical {
            line.widthAnchor.constraint(equalToConstant: 1).isActive = true
        } else {
            line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        }
        return line
    }
    private func spacer() -> NSView {
        let v = NSView()
        v.setContentHuggingPriority(.init(1), for: .horizontal)
        v.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return v
    }
    private func row(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
        let s = NSStackView(views: views); s.orientation = .horizontal; s.alignment = .centerY; s.spacing = spacing; return s
    }
    private func scroller(_ table: NSTableView, height: CGFloat, drawsBackground: Bool = true) -> NSScrollView {
        let scroll = NSScrollView(); scroll.borderType = .noBorder; scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false; scroll.autohidesScrollers = true
        scroll.drawsBackground = drawsBackground
        if drawsBackground { scroll.backgroundColor = MultiPalette.panel }
        scroll.documentView = table
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: height).isActive = true
        return scroll
    }
    private func addColumn(_ table: NSTableView, _ id: String, _ title: String, _ width: CGFloat,
                           minWidth: CGFloat = 44, maxWidth: CGFloat? = nil, align: NSTextAlignment = .left) {
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
        col.headerCell = MultiTableHeaderCell(textCell: title)
        col.title = title; col.width = width; col.minWidth = minWidth
        if let maxWidth = maxWidth { col.maxWidth = maxWidth }
        col.headerCell.alignment = align
        if id != "check" {
            col.headerToolTip = "点击排序：默认方向 → 反向 → 恢复综合排榜"
        }
        table.addTableColumn(col)
    }
    private func buildWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 800),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.title = "Clash 多订阅测速助手"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.backgroundColor = MultiPalette.background
        window.minSize = minimumWindowContentSize
        window.contentMinSize = minimumWindowContentSize
        window.center(); window.delegate = self
        window.setContentSize(preferredWindowContentSize)
#if !MULTI_UI_TEST
        window.setFrameAutosaveName("ClashMultiSpeedHelperMainWindow")
        let minFrameSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: minimumWindowContentSize)).size
        if window.frame.width < minFrameSize.width || window.frame.height < minFrameSize.height {
            window.setContentSize(preferredWindowContentSize)
            window.center()
        }
#else
        window.center()
#endif

        let rootCanvas = MultiClearAmbientCanvas(frame: NSRect(x: 0, y: 0, width: 1240, height: 800))
        window.contentView = rootCanvas
        funnelButton.isProminent = true
        funnelButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 132).isActive = true
        startButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 86).isActive = true

        // Wire all actions (preserving exact single-occurrence E2E action anchors)
        selectAllProfilesButton.target = self; selectAllProfilesButton.action = #selector(selectAllProfiles(_:))
        clearProfilesButton.target = self; clearProfilesButton.action = #selector(clearAllProfiles(_:))
        refreshButton.target = self; refreshButton.action = #selector(refresh(_:))
        dedupToggleButton.target = self; dedupToggleButton.action = #selector(toggleDedupPressed(_:))
        dedupToggleButton.toolTip = "合并不同订阅中指向同一物理服务器的重复节点，减少重复测速与流量浪费"
        advancedToggleButton.target = self; advancedToggleButton.action = #selector(toggleAdvancedDrawerPressed(_:))
        advancedToggleButton.toolTip = "展开或收起手动测速参数、定时任务、后台巡检与 TSV 导出"
        presetEcoButton.tag = MultiSpeedPreset.eco.rawValue
        presetBalancedButton.tag = MultiSpeedPreset.balanced.rawValue
        presetAccurateButton.tag = MultiSpeedPreset.accurate.rawValue
        for btn in [presetEcoButton, presetBalancedButton, presetAccurateButton] {
            btn.target = self; btn.action = #selector(speedPresetSelected(_:))
        }
        presetEcoButton.toolTip = "省流：0流量秒扫后，仅对前 8 名做 3 秒稳态测速（省流快速）"
        presetBalancedButton.toolTip = "均衡（推荐）：0流量秒扫后，前 12 名做 4 秒稳态测速，前 3 名独占确认"
        presetAccurateButton.toolTip = "精准：0流量秒扫后，前 12 名逐个独占带宽做 5 秒稳态测速"
        recommendProbeButton.target = self; recommendProbeButton.action = #selector(startInstantProbe(_:))
        recommendProbeButton.toolTip = "0 流量高并发探活所有去重节点（不消耗下载流量），快速测出连通性与中位延迟"
        expandTableButton.target = self; expandTableButton.action = #selector(expandFullTablePressed(_:))
        recommendFooterButton.target = self; recommendFooterButton.action = #selector(expandFullTablePressed(_:))
        collapseTableButton.target = self; collapseTableButton.action = #selector(collapseFullTablePressed(_:))
        funnelButton.target = self; funnelButton.action = #selector(startFunnelTest(_:))
        funnelButton.toolTip = "自动合并重复节点 → 0流量并发秒扫 → 对低延迟候选执行稳态带宽测速并推荐 Top 5"
        probeButton.target = self; probeButton.action = #selector(startInstantProbe(_:))
        probeButton.toolTip = "0 流量高并发探活所有勾选节点（不下载测试文件），排清死节点并测出中位延迟与抖动"
        selectOnlyFilteredButton.target = self; selectOnlyFilteredButton.action = #selector(selectOnlyFilteredNodes(_:))
        selectOnlyFilteredButton.toolTip = "仅勾选当前筛选出的节点，自动取消其余未显示的节点"
        selectOnlyFilteredButton.isHidden = true
        uncheckDeadButton.target = self; uncheckDeadButton.action = #selector(uncheckDeadNodes(_:))
        uncheckDeadButton.toolTip = "一键取消勾选所有探活或测速不可用的节点，避免下次测速浪费流量"
        uncheckDeadButton.isHidden = true
        loadTestButton.target = self; loadTestButton.action = #selector(startLoadTest(_:))
        loadTestButton.toolTip = "临时按 2 并发、精确 4 流、每节点 20 MiB 对当前勾选节点加压测速（测完自动恢复原参数）"
        switchResultButton.target = self; switchResultButton.action = #selector(switchSelectedResult(_:))
        undoSwitchButton.target = self; undoSwitchButton.action = #selector(undoLastSwitch(_:)); undoSwitchButton.isHidden = true
        champQuickSwitchButton.target = self; champQuickSwitchButton.action = #selector(switchChampionRoute(_:))
        champRetestButton.target = self; champRetestButton.action = #selector(retestChampionRoute(_:))
        filterAllButton.tag = 0; filterAllButton.target = self; filterAllButton.action = #selector(statusFilterChanged(_:))
        filterValidButton.tag = 1; filterValidButton.target = self; filterValidButton.action = #selector(statusFilterChanged(_:))
        filterTestingButton.tag = 2; filterTestingButton.target = self; filterTestingButton.action = #selector(statusFilterChanged(_:))
        filterFailedButton.tag = 3; filterFailedButton.target = self; filterFailedButton.action = #selector(statusFilterChanged(_:))
        startButton.target = self; startButton.action = #selector(startManual(_:)); startButton.keyEquivalent = "\r"; startButton.keyEquivalentModifierMask = [.command]
        startButton.toolTip = "按当前手动参数测速已勾选节点（快捷键 ⌘↩）"
        stopButton.target = self; stopButton.action = #selector(stop(_:))
        copyButton.target = self; copyButton.action = #selector(exportTSVFile(_:))
        copyButton.toolTip = "保存为 UTF-8 TSV 文件并同步复制到剪贴板（快捷键 ⌘⇧E；仅复制可用 ⌘⇧C）"
        selectTopNButton.target = self; selectTopNButton.action = #selector(selectTopNNodes(_:))
        selectShownButton.target = self; selectShownButton.action = #selector(selectShownNodes(_:))
        clearShownButton.target = self; clearShownButton.action = #selector(clearShownNodes(_:))
        refreshGroupsButton.target = self; refreshGroupsButton.action = #selector(refreshGroups(_:))
        scheduleButton.target = self; scheduleButton.action = #selector(toggleSchedule(_:))
        liveModeButton.tag = MultiWorkbenchViewMode.live.rawValue
        historyModeButton.tag = MultiWorkbenchViewMode.history.rawValue
        liveModeButton.target = self; liveModeButton.action = #selector(viewModeChanged(_:))
        historyModeButton.target = self; historyModeButton.action = #selector(viewModeChanged(_:))
        patrolButton.target = self; patrolButton.action = #selector(togglePatrol(_:))
        patrolInfoButton.target = self; patrolInfoButton.action = #selector(togglePatrolInfoPopover(_:))
        patrolInfoButton.widthAnchor.constraint(equalToConstant: 22).isActive = true
        patrolInfoButton.setAccessibilityLabel("智能巡检功能说明")
        historySelectAllButton.target = self; historySelectAllButton.action = #selector(historySelectAllVisible(_:))
        historyClearSelectionButton.target = self; historyClearSelectionButton.action = #selector(historyClearSelection(_:))
        for btn in [historyWin24hButton, historyWin7dButton, historyWin30dButton, historyWinPeakButton] {
            btn.target = self; btn.action = #selector(historyWindowChanged(_:))
        }
        historyWin24hButton.tag = TelemetryWindow.hours24.rawValue
        historyWin7dButton.tag = TelemetryWindow.days7.rawValue
        historyWin30dButton.tag = TelemetryWindow.days30.rawValue
        historyWinPeakButton.tag = TelemetryWindow.peakHours.rawValue
        historySelectedOnlyButton.target = self; historySelectedOnlyButton.action = #selector(toggleHistorySelectedOnly(_:))
        historySearch.target = self; historySearch.action = #selector(filterHistory(_:))
        historySearch.sendsSearchStringImmediately = true
        clearHistoryButton.target = self; clearHistoryButton.action = #selector(clearHistoryPressed(_:))
        trayMinimizeButton.font = .systemFont(ofSize: 11, weight: .medium)
        trayMinimizeButton.controlSize = .small
        trayMinimizeButton.state = minimizeToTrayOnClose ? .on : .off
        trayMinimizeButton.target = self; trayMinimizeButton.action = #selector(toggleMinimizeToTrayOnClose(_:))
        trayMinimizeButton.toolTip = "开启后关闭窗口将隐藏到顶部菜单栏托盘继续后台运行；从托盘点「退出应用」或按 ⌘Q 才真正退出"
        trayMinimizeButton.setContentHuggingPriority(.required, for: .horizontal)
        hideToTrayButton.target = self; hideToTrayButton.action = #selector(hideToTrayPressed(_:))
        hideToTrayButton.toolTip = "立即隐藏主窗口到顶部菜单栏托盘，测速、定时与智能巡检继续在后台运行"
        setupTrayMenu()

        // =========================================================================
        // 1. TOP COMMAND BAR (Height: 54 pt)
        // =========================================================================
        let topBar = NSView()
        topBar.translatesAutoresizingMaskIntoConstraints = false

        let brandOrb = MultiClearFrostedSurface(style: .clearPrimary, cornerRadius: 13, isCapsule: true)
        brandOrb.translatesAutoresizingMaskIntoConstraints = false
        brandOrb.widthAnchor.constraint(equalToConstant: 26).isActive = true
        brandOrb.heightAnchor.constraint(equalToConstant: 26).isActive = true
        let brandIcon = symbolIcon("waveform.path", color: MultiPalette.accent, size: 12.5)
        brandIcon.translatesAutoresizingMaskIntoConstraints = false
        brandOrb.addSubview(brandIcon)
        NSLayoutConstraint.activate([
            brandIcon.centerXAnchor.constraint(equalTo: brandOrb.centerXAnchor),
            brandIcon.centerYAnchor.constraint(equalTo: brandOrb.centerYAnchor)
        ])

        let appTitle = label("Clash 测速工作台", size: 14, weight: .semibold)
        let verPillSurface = MultiClearFrostedSurface(style: .clearSubtle, cornerRadius: 10, isCapsule: true)
        let verLabel = label("Mihomo", size: 10.5, weight: .medium, color: MultiPalette.muted)
        verLabel.translatesAutoresizingMaskIntoConstraints = false
        verPillSurface.addSubview(verLabel)
        NSLayoutConstraint.activate([
            verLabel.leadingAnchor.constraint(equalTo: verPillSurface.leadingAnchor, constant: 9),
            verLabel.trailingAnchor.constraint(equalTo: verPillSurface.trailingAnchor, constant: -9),
            verLabel.centerYAnchor.constraint(equalTo: verPillSurface.centerYAnchor),
            verPillSurface.heightAnchor.constraint(equalToConstant: 20)
        ])

        let modeSwitchPill = MultiClearFrostedSurface(style: .clearSecondary, cornerRadius: 15, isCapsule: true)
        modeSwitchPill.translatesAutoresizingMaskIntoConstraints = false
        modeSwitchPill.heightAnchor.constraint(equalToConstant: 30).isActive = true
        let modeSwitchRow = row([liveModeButton, historyModeButton], spacing: 3)
        modeSwitchRow.translatesAutoresizingMaskIntoConstraints = false
        modeSwitchPill.addSubview(modeSwitchRow)
        NSLayoutConstraint.activate([
            modeSwitchRow.leadingAnchor.constraint(equalTo: modeSwitchPill.leadingAnchor, constant: 4),
            modeSwitchRow.trailingAnchor.constraint(equalTo: modeSwitchPill.trailingAnchor, constant: -4),
            modeSwitchRow.centerYAnchor.constraint(equalTo: modeSwitchPill.centerYAnchor)
        ])

        let topBarRow = row([
            brandOrb, appTitle, verPillSurface,
            spacer(),
            modeSwitchPill,
            spacer(),
            advancedToggleButton, stopButton, funnelButton
        ], spacing: 8)
        topBarRow.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(topBarRow)
        NSLayoutConstraint.activate([
            topBarRow.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 86),
            topBarRow.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -24),
            topBarRow.centerYAnchor.constraint(equalTo: topBar.centerYAnchor, constant: 2),
            topBar.heightAnchor.constraint(equalToConstant: 54)
        ])

        // =========================================================================
        // 2. ORIGINAL SPLIT DECK: champion and subscription matrix.
        // =========================================================================
        let topDeck = NSView()
        topDeck.translatesAutoresizingMaskIntoConstraints = false

        let champCard = champCardView
        champCard.translatesAutoresizingMaskIntoConstraints = false

        let champTag = label("最优路由", size: 11, weight: .semibold, color: MultiPalette.muted, monospacedDigits: true)
        champTag.lineBreakMode = .byTruncatingTail
        champTag.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        champTagLabel = champTag
        champScoreLabel.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .bold)
        champScoreLabel.textColor = MultiPalette.accent
        champScoreLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        champScoreLabel.setContentHuggingPriority(.required, for: .horizontal)
        let champScoreBadge = MultiClearFrostedSurface(style: .clearPrimary, cornerRadius: 12, isCapsule: true)
        champScoreBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
        champScoreLabel.translatesAutoresizingMaskIntoConstraints = false
        champScoreBadge.addSubview(champScoreLabel)
        NSLayoutConstraint.activate([
            champScoreLabel.leadingAnchor.constraint(equalTo: champScoreBadge.leadingAnchor, constant: 10),
            champScoreLabel.trailingAnchor.constraint(equalTo: champScoreBadge.trailingAnchor, constant: -10),
            champScoreLabel.centerYAnchor.constraint(equalTo: champScoreBadge.centerYAnchor),
            champScoreBadge.heightAnchor.constraint(equalToConstant: 24)
        ])
        let champTopRow = row([champTag, spacer(), champRetestButton, champQuickSwitchButton, champScoreBadge], spacing: 6)

        champNodeLabel.font = .systemFont(ofSize: 16.5, weight: .bold)
        champNodeLabel.textColor = MultiPalette.text
        champNodeLabel.lineBreakMode = .byTruncatingTail

        champSubLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        champSubLabel.textColor = MultiPalette.muted
        champSubLabel.lineBreakMode = .byTruncatingTail

        champTelemetryStrip.translatesAutoresizingMaskIntoConstraints = false
        champTelemetryStrip.heightAnchor.constraint(equalToConstant: 38).isActive = true

        champSpeedLabel.font = .monospacedDigitSystemFont(ofSize: 23, weight: .semibold)
        champSpeedLabel.textColor = MultiPalette.faint
        champSpeedUnitLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        champSpeedUnitLabel.textColor = MultiPalette.muted
        champMetaLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        champMetaLabel.textColor = MultiPalette.muted
        champMetaLabel.isHidden = true

        champSparkline.translatesAutoresizingMaskIntoConstraints = false
        champSparkline.setAccessibilityElement(false)
        champSparkline.toolTip = "当前吞吐量示意，不代表历史曲线"
        champSparkline.widthAnchor.constraint(equalToConstant: 88).isActive = true
        champSparkline.heightAnchor.constraint(equalToConstant: 26).isActive = true

        champReadyLabel.font = .systemFont(ofSize: 10.5, weight: .bold)
        champReadyLabel.textColor = MultiPalette.success
        let champReadyPill = champReadyPillSurface
        champReadyPill.isInteractive = true
        champReadyPill.toolTip = "点击定位当前正在使用的节点 (⌘J)"
        champReadyPill.setAccessibilityElement(true)
        champReadyPill.setAccessibilityRole(.button)
        champReadyPill.setAccessibilityLabel("定位当前使用节点")
        champReadyPill.onAccessibilityPress = { [weak self] in self?.jumpToActiveClashNode(nil) }
        champReadyPill.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(jumpToActiveClashNode(_:))))
        champReadyLabel.translatesAutoresizingMaskIntoConstraints = false
        champReadyPill.addSubview(champReadyLabel)
        NSLayoutConstraint.activate([
            champReadyLabel.leadingAnchor.constraint(equalTo: champReadyPill.leadingAnchor, constant: 9),
            champReadyLabel.trailingAnchor.constraint(equalTo: champReadyPill.trailingAnchor, constant: -9),
            champReadyLabel.centerYAnchor.constraint(equalTo: champReadyPill.centerYAnchor),
            champReadyPill.heightAnchor.constraint(equalToConstant: 22)
        ])

        let champBottomRow = row([
            champSpeedLabel, champSpeedUnitLabel, spacer(),
            champSparkline, champReadyPill
        ], spacing: 8)
        let vSpacer = NSView()
        vSpacer.setContentHuggingPriority(.init(1), for: .vertical)
        vSpacer.setContentCompressionResistancePriority(.init(1), for: .vertical)
        let champStack = NSStackView(views: [champTopRow, champNodeLabel, champSubLabel, champTelemetryStrip, vSpacer, champBottomRow])
        champStack.orientation = .vertical; champStack.alignment = .leading; champStack.spacing = 4
        champStack.setCustomSpacing(2, after: champNodeLabel)
        champStack.setCustomSpacing(6, after: champSubLabel)
        champStack.setCustomSpacing(4, after: champTelemetryStrip)
        champStack.setCustomSpacing(2, after: vSpacer)
        champStack.translatesAutoresizingMaskIntoConstraints = false
        champCard.addSubview(champStack)
        NSLayoutConstraint.activate([
            champTopRow.widthAnchor.constraint(equalTo: champStack.widthAnchor),
            champNodeLabel.widthAnchor.constraint(equalTo: champStack.widthAnchor),
            champSubLabel.widthAnchor.constraint(equalTo: champStack.widthAnchor),
            champTelemetryStrip.widthAnchor.constraint(equalTo: champStack.widthAnchor),
            champBottomRow.widthAnchor.constraint(equalTo: champStack.widthAnchor),
            champStack.leadingAnchor.constraint(equalTo: champCard.leadingAnchor, constant: 18),
            champStack.trailingAnchor.constraint(equalTo: champCard.trailingAnchor, constant: -18),
            champStack.topAnchor.constraint(equalTo: champCard.topAnchor, constant: 12),
            champStack.bottomAnchor.constraint(equalTo: champCard.bottomAnchor, constant: -10)
        ])

        // Right Matrix Card: Subscription Pills + Compact Table + Capsule Parameter Strip
        let matrixCard = MultiClearFrostedSurface(style: .frostedCard, cornerRadius: 14, isCapsule: false)
        matrixCard.translatesAutoresizingMaskIntoConstraints = false

        trafficEstimate.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        trafficEstimate.textColor = MultiPalette.muted
        trafficEstimate.lineBreakMode = .byTruncatingTail

        let matrixHeaderRow = row([
            label("订阅源", size: 12.5, weight: .semibold),
            trafficEstimate,
            spacer(),
            selectAllProfilesButton,
            clearProfilesButton,
            refreshButton
        ], spacing: 8)

        subPillsStack.orientation = .horizontal
        subPillsStack.alignment = .centerY
        subPillsStack.spacing = 8
        subPillsStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        // Keep profileTable in the view hierarchy (compact alongside pills) so programmatic E2E & accessibility work seamlessly
        profileTable.delegate = self; profileTable.dataSource = self; profileTable.rowHeight = 24
        profileTable.intercellSpacing = NSSize(width: 4, height: 1)
        profileTable.headerView = nil
        profileTable.backgroundColor = .clear
        profileTable.usesAlternatingRowBackgroundColors = false
        if #available(macOS 11.0, *) { profileTable.style = .plain }
        profileTable.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        addColumn(profileTable, "select", "勾选", 24, minWidth: 22, maxWidth: 28, align: .center)
        addColumn(profileTable, "profile", "订阅名称", 160, minWidth: 100)
        let profilesScroll = scroller(profileTable, height: 28, drawsBackground: false)
        profilesScroll.isHidden = true
        profilesScroll.widthAnchor.constraint(equalToConstant: 1).isActive = true
        profilesScroll.heightAnchor.constraint(equalToConstant: 28).isActive = true

        let subPillsScroll = NSScrollView()
        subPillsScroll.drawsBackground = false
        subPillsScroll.borderType = .noBorder
        subPillsScroll.hasHorizontalScroller = false
        subPillsScroll.hasVerticalScroller = false
        subPillsScroll.translatesAutoresizingMaskIntoConstraints = false
        subPillsScroll.heightAnchor.constraint(equalToConstant: 30).isActive = true
        subPillsStack.translatesAutoresizingMaskIntoConstraints = false
        subPillsScroll.documentView = subPillsStack
        NSLayoutConstraint.activate([
            subPillsStack.leadingAnchor.constraint(equalTo: subPillsScroll.contentView.leadingAnchor),
            subPillsStack.topAnchor.constraint(equalTo: subPillsScroll.contentView.topAnchor),
            subPillsStack.bottomAnchor.constraint(equalTo: subPillsScroll.contentView.bottomAnchor),
            subPillsStack.heightAnchor.constraint(equalTo: subPillsScroll.heightAnchor)
        ])

        let subMidRow = row([subPillsScroll, profilesScroll], spacing: 8)

        func makeCapsuleDivider() -> NSView {
            let v = MultiSurfaceView(fill: MultiPalette.divider, fillAlpha: 1.0, border: nil, cornerRadius: 0, borderWidth: 0)
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalToConstant: 1).isActive = true
            v.heightAnchor.constraint(equalToConstant: 13).isActive = true
            return v
        }
        func styleBorderlessPopup(_ popup: NSPopUpButton, font: NSFont) {
            popup.isBordered = false
            popup.controlSize = .small
            popup.font = font
            popup.heightAnchor.constraint(greaterThanOrEqualToConstant: 18).isActive = true
        }

        groupPopup.addItem(withTitle: "请选择当前订阅策略组")
        styleBorderlessPopup(groupPopup, font: .systemFont(ofSize: 11.5, weight: .semibold))
        groupPopup.target = self; groupPopup.action = #selector(groupChanged(_:))
        groupPopup.widthAnchor.constraint(equalToConstant: 172).isActive = true

        let groupSelectorPill = MultiClearFrostedSurface(style: .clearSecondary, cornerRadius: 15, isCapsule: true)
        groupSelectorPill.translatesAutoresizingMaskIntoConstraints = false
        groupSelectorPill.heightAnchor.constraint(equalToConstant: 30).isActive = true
        let groupSelectorRow = row([
            symbolIcon("arrow.triangle.branch", color: MultiPalette.accent, size: 11.5),
            label("策略组", size: 11, weight: .medium, color: MultiPalette.muted),
            makeCapsuleDivider(),
            groupPopup
        ], spacing: 6)
        groupSelectorRow.translatesAutoresizingMaskIntoConstraints = false
        groupSelectorPill.addSubview(groupSelectorRow)
        NSLayoutConstraint.activate([
            groupSelectorRow.leadingAnchor.constraint(equalTo: groupSelectorPill.leadingAnchor, constant: 11),
            groupSelectorRow.trailingAnchor.constraint(equalTo: groupSelectorPill.trailingAnchor, constant: -8),
            groupSelectorRow.centerYAnchor.constraint(equalTo: groupSelectorPill.centerYAnchor)
        ])

        autoSwitch.state = .on
        autoSwitch.target = self; autoSwitch.action = #selector(configurationChanged(_:))

        healthStatusLabel.font = .systemFont(ofSize: 10.5, weight: .semibold)
        healthStatusLabel.textColor = MultiPalette.muted
        healthStatusLabel.lineBreakMode = .byTruncatingTail
        healthStatusLabel.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        healthStatusPill.translatesAutoresizingMaskIntoConstraints = false
        healthStatusPill.isInteractive = true
        healthStatusPill.setAccessibilityElement(true)
        healthStatusPill.setAccessibilityRole(.button)
        healthStatusPill.setAccessibilityLabel("立即探测当前活跃节点延迟")
        healthStatusPill.toolTip = "点击立即探测当前活跃节点延迟"
        healthStatusPill.onAccessibilityPress = { [weak self] in self?.manualHealthProbePressed(nil) }
        let healthClick = NSClickGestureRecognizer(target: self, action: #selector(manualHealthProbePressed(_:)))
        healthStatusPill.addGestureRecognizer(healthClick)
        healthStatusPill.heightAnchor.constraint(equalToConstant: 28).isActive = true
        healthStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        healthStatusPill.addSubview(healthStatusLabel)
        NSLayoutConstraint.activate([
            healthStatusLabel.leadingAnchor.constraint(equalTo: healthStatusPill.leadingAnchor, constant: 10),
            healthStatusLabel.trailingAnchor.constraint(equalTo: healthStatusPill.trailingAnchor, constant: -10),
            healthStatusLabel.centerYAnchor.constraint(equalTo: healthStatusPill.centerYAnchor)
        ])

        let strategyRouteRow = row([
            groupSelectorPill,
            refreshGroupsButton,
            autoSwitch,
            spacer(),
            healthStatusPill
        ], spacing: 7)

        let presetPill = MultiClearFrostedSurface(style: .clearSecondary, cornerRadius: 14, isCapsule: true)
        presetPill.translatesAutoresizingMaskIntoConstraints = false
        presetPill.heightAnchor.constraint(equalToConstant: 28).isActive = true
        let presetRowInner = row([presetEcoButton, presetBalancedButton, presetAccurateButton], spacing: 2)
        presetRowInner.translatesAutoresizingMaskIntoConstraints = false
        presetPill.addSubview(presetRowInner)
        NSLayoutConstraint.activate([
            presetRowInner.leadingAnchor.constraint(equalTo: presetPill.leadingAnchor, constant: 3),
            presetRowInner.trailingAnchor.constraint(equalTo: presetPill.trailingAnchor, constant: -3),
            presetRowInner.centerYAnchor.constraint(equalTo: presetPill.centerYAnchor)
        ])

        recommendForecastLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        recommendForecastLabel.textColor = MultiPalette.muted
        recommendForecastLabel.lineBreakMode = .byTruncatingTail
        recommendForecastLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let presetSummaryRow = row([
            presetPill,
            recommendForecastLabel,
            spacer(),
            dedupToggleButton
        ], spacing: 8)
        presetSummaryRow.setClippingResistancePriority(.defaultLow, for: .horizontal)

        let matrixStack = NSStackView(views: [matrixHeaderRow, subMidRow, strategyRouteRow, presetSummaryRow])
        matrixStack.orientation = .vertical; matrixStack.alignment = .leading; matrixStack.spacing = 7
        matrixStack.translatesAutoresizingMaskIntoConstraints = false
        matrixCard.addSubview(matrixStack)
        NSLayoutConstraint.activate([
            matrixHeaderRow.widthAnchor.constraint(equalTo: matrixStack.widthAnchor),
            subMidRow.widthAnchor.constraint(equalTo: matrixStack.widthAnchor),
            strategyRouteRow.widthAnchor.constraint(equalTo: matrixStack.widthAnchor),
            presetSummaryRow.widthAnchor.constraint(equalTo: matrixStack.widthAnchor),
            matrixStack.leadingAnchor.constraint(equalTo: matrixCard.leadingAnchor, constant: 16),
            matrixStack.trailingAnchor.constraint(equalTo: matrixCard.trailingAnchor, constant: -16),
            matrixStack.topAnchor.constraint(equalTo: matrixCard.topAnchor, constant: 12),
            matrixStack.bottomAnchor.constraint(equalTo: matrixCard.bottomAnchor, constant: -12)
        ])

        topDeck.addSubview(champCard)
        topDeck.addSubview(matrixCard)
        NSLayoutConstraint.activate([
            champCard.leadingAnchor.constraint(equalTo: topDeck.leadingAnchor),
            champCard.topAnchor.constraint(equalTo: topDeck.topAnchor),
            champCard.bottomAnchor.constraint(equalTo: topDeck.bottomAnchor),
            champCard.widthAnchor.constraint(equalToConstant: 382),

            matrixCard.leadingAnchor.constraint(equalTo: champCard.trailingAnchor, constant: 14),
            matrixCard.trailingAnchor.constraint(equalTo: topDeck.trailingAnchor),
            matrixCard.topAnchor.constraint(equalTo: topDeck.topAnchor),
            matrixCard.bottomAnchor.constraint(equalTo: topDeck.bottomAnchor),
            topDeck.heightAnchor.constraint(equalToConstant: 176)
        ])

        // =========================================================================
        // 2.5 COLLAPSIBLE ADVANCED PARAMETERS & AUTOMATION DRAWER
        // =========================================================================
        parallelBox.addItems(withObjectValues: (1...10).map(String.init)); parallelBox.stringValue = "10"
        parallelBox.controlSize = .small
        parallelBox.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .bold)
        parallelBox.numberOfVisibleItems = 10; parallelBox.delegate = self; parallelBox.target = self; parallelBox.action = #selector(configurationChanged(_:))
        parallelBox.widthAnchor.constraint(equalToConstant: 44).isActive = true

        sizePopup.addItems(withTitles: sizeLabels); sizePopup.selectItem(at: 4)
        styleBorderlessPopup(sizePopup, font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold))
        sizePopup.widthAnchor.constraint(equalToConstant: 66).isActive = true

        modePopup.addItems(withTitles: ["快速 (2流)", "精确 (4流)"])
        styleBorderlessPopup(modePopup, font: .systemFont(ofSize: 11.5, weight: .semibold))
        modePopup.widthAnchor.constraint(equalToConstant: 90).isActive = true
        for popup in [sizePopup, modePopup] { popup.target = self; popup.action = #selector(configurationChanged(_:)) }

        intervalPopup.addItems(withTitles: ["15 分钟", "30 分钟", "1 小时", "2 小时", "6 小时", "12 小时", "24 小时"])
        styleBorderlessPopup(intervalPopup, font: .systemFont(ofSize: 11.5, weight: .semibold))
        intervalPopup.target = self; intervalPopup.action = #selector(configurationChanged(_:))
        intervalPopup.widthAnchor.constraint(equalToConstant: 62).isActive = true

        scheduleStatus.font = .systemFont(ofSize: 10.5, weight: .medium)
        scheduleStatus.textColor = MultiPalette.muted
        scheduleStatus.toolTip = "定时未启用（支持托盘后台运行；退出应用后停止）"
        scheduleStatus.lineBreakMode = .byTruncatingTail
        scheduleStatus.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        func wrapParamPill(_ titleText: String, control: NSView, trailing: NSView? = nil) -> NSView {
            let pill = MultiClearFrostedSurface(style: .clearSecondary, cornerRadius: 15, isCapsule: true)
            pill.translatesAutoresizingMaskIntoConstraints = false
            pill.heightAnchor.constraint(equalToConstant: 28).isActive = true
            var items: [NSView] = [
                label(titleText, size: 11, weight: .medium, color: MultiPalette.muted),
                makeCapsuleDivider(),
                control
            ]
            if let trailing = trailing { items.append(trailing) }
            let r = row(items, spacing: 5)
            r.translatesAutoresizingMaskIntoConstraints = false
            pill.addSubview(r)
            NSLayoutConstraint.activate([
                r.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 9),
                r.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -6),
                r.centerYAnchor.constraint(equalTo: pill.centerYAnchor)
            ])
            return pill
        }

        let pPill1 = wrapParamPill("并发", control: parallelBox)
        let pPill2 = wrapParamPill("包大小", control: sizePopup)
        let pPill3 = wrapParamPill("模式", control: modePopup)
        let pPill4 = wrapParamPill("定时", control: intervalPopup, trailing: scheduleButton)

        let paramStripRow = row([pPill1, pPill2, pPill3, pPill4, spacer(), copyButton, loadTestButton, startButton], spacing: 6)
        paramStripRow.setClippingResistancePriority(.defaultLow, for: .horizontal)

        patrolQuotaPopup.addItems(withTitles: patrolQuotaLabels)
        patrolQuotaPopup.selectItem(at: 1)
        styleBorderlessPopup(patrolQuotaPopup, font: .monospacedDigitSystemFont(ofSize: 11, weight: .semibold))
        patrolQuotaPopup.target = self; patrolQuotaPopup.action = #selector(patrolQuotaChanged(_:))
        patrolQuotaPopup.widthAnchor.constraint(equalToConstant: 92).isActive = true

        patrolAutoSwitch.state = .off
        patrolAutoSwitch.target = self; patrolAutoSwitch.action = #selector(patrolAutoSwitchChanged(_:))

        let patrolPill = MultiClearFrostedSurface(style: .clearSecondary, cornerRadius: 14, isCapsule: true)
        patrolPill.translatesAutoresizingMaskIntoConstraints = false
        patrolPill.heightAnchor.constraint(equalToConstant: 28).isActive = true
        let patrolPillRow = row([
            symbolIcon("antenna.radiowaves.left.and.right", color: MultiPalette.accent, size: 11),
            label("后台巡检", size: 11, weight: .medium, color: MultiPalette.muted),
            makeCapsuleDivider(),
            patrolQuotaPopup,
            patrolAutoSwitch,
            patrolButton,
            patrolInfoButton
        ], spacing: 5)
        patrolPillRow.translatesAutoresizingMaskIntoConstraints = false
        patrolPill.addSubview(patrolPillRow)
        NSLayoutConstraint.activate([
            patrolPillRow.leadingAnchor.constraint(equalTo: patrolPill.leadingAnchor, constant: 9),
            patrolPillRow.trailingAnchor.constraint(equalTo: patrolPill.trailingAnchor, constant: -6),
            patrolPillRow.centerYAnchor.constraint(equalTo: patrolPill.centerYAnchor)
        ])

        patrolStatusLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        patrolStatusLabel.textColor = MultiPalette.muted
        patrolStatusLabel.lineBreakMode = .byTruncatingTail
        patrolStatusLabel.setContentCompressionResistancePriority(.init(240), for: .horizontal)
        patrolStatusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let patrolStripRow = row([patrolPill, patrolStatusLabel, spacer(), scheduleStatus, trayMinimizeButton], spacing: 8)
        patrolStripRow.setClippingResistancePriority(.defaultLow, for: .horizontal)

        advancedDrawerSurface.translatesAutoresizingMaskIntoConstraints = false
        let advancedStack = NSStackView(views: [paramStripRow, patrolStripRow])
        advancedStack.orientation = .vertical; advancedStack.alignment = .leading; advancedStack.spacing = 6
        advancedStack.translatesAutoresizingMaskIntoConstraints = false
        advancedDrawerSurface.addSubview(advancedStack)
        NSLayoutConstraint.activate([
            paramStripRow.widthAnchor.constraint(equalTo: advancedStack.widthAnchor),
            patrolStripRow.widthAnchor.constraint(equalTo: advancedStack.widthAnchor),
            advancedStack.leadingAnchor.constraint(equalTo: advancedDrawerSurface.leadingAnchor, constant: 14),
            advancedStack.trailingAnchor.constraint(equalTo: advancedDrawerSurface.trailingAnchor, constant: -14),
            advancedStack.topAnchor.constraint(equalTo: advancedDrawerSurface.topAnchor, constant: 8),
            advancedStack.bottomAnchor.constraint(equalTo: advancedDrawerSurface.bottomAnchor, constant: -8)
        ])

        // =========================================================================
        // 3. CENTER TELEMETRY TABLE CARD (Frosted Glass + Top-N Selection)
        // =========================================================================
        let tableCard = MultiClearFrostedSurface(style: .frostedCard, cornerRadius: 14, isCapsule: false)
        tableCard.translatesAutoresizingMaskIntoConstraints = false
        self.tableCardView = tableCard

        nodeCount.font = .monospacedDigitSystemFont(ofSize: 11, weight: .bold)
        nodeCount.textColor = MultiPalette.accent
        let countPill = MultiClearFrostedSurface(style: .clearPrimary, cornerRadius: 11, isCapsule: true)
        nodeCount.translatesAutoresizingMaskIntoConstraints = false
        countPill.addSubview(nodeCount)
        NSLayoutConstraint.activate([
            nodeCount.leadingAnchor.constraint(equalTo: countPill.leadingAnchor, constant: 10),
            nodeCount.trailingAnchor.constraint(equalTo: countPill.trailingAnchor, constant: -10),
            nodeCount.centerYAnchor.constraint(equalTo: countPill.centerYAnchor),
            countPill.heightAnchor.constraint(equalToConstant: 22)
        ])

        nodeSearch.placeholderString = "搜索订阅、节点或协议 (⌘F)"
        nodeSearch.target = self; nodeSearch.action = #selector(filterNodes(_:))
        nodeSearch.sendsSearchStringImmediately = true
        nodeSearch.controlSize = .small
        nodeSearch.font = .systemFont(ofSize: 11.5)
        nodeSearch.widthAnchor.constraint(lessThanOrEqualToConstant: 196).isActive = true
        nodeSearch.widthAnchor.constraint(greaterThanOrEqualToConstant: 108).isActive = true
        let preferredSearchWidth = nodeSearch.widthAnchor.constraint(equalToConstant: 196)
        preferredSearchWidth.priority = .defaultLow; preferredSearchWidth.isActive = true

        topNBox.addItems(withObjectValues: ["3", "5", "10", "15", "20", "30", "50"])
        topNBox.stringValue = "10"
        topNBox.controlSize = .small
        topNBox.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .bold)
        topNBox.numberOfVisibleItems = 7
        topNBox.target = self; topNBox.action = #selector(selectTopNNodes(_:))
        topNBox.widthAnchor.constraint(equalToConstant: 44).isActive = true

        let topNPill = MultiClearFrostedSurface(style: .clearSecondary, cornerRadius: 14, isCapsule: true)
        topNPill.translatesAutoresizingMaskIntoConstraints = false
        topNPill.heightAnchor.constraint(equalToConstant: 28).isActive = true
        let topNPillRow = row([
            label("前", size: 11, weight: .medium, color: MultiPalette.muted),
            topNBox,
            label("项", size: 11, weight: .medium, color: MultiPalette.muted)
        ], spacing: 4)
        topNPillRow.translatesAutoresizingMaskIntoConstraints = false
        topNPill.addSubview(topNPillRow)
        NSLayoutConstraint.activate([
            topNPillRow.leadingAnchor.constraint(equalTo: topNPill.leadingAnchor, constant: 7),
            topNPillRow.trailingAnchor.constraint(equalTo: topNPill.trailingAnchor, constant: -7),
            topNPillRow.centerYAnchor.constraint(equalTo: topNPill.centerYAnchor)
        ])

        let tableToolbar = row([
            label("全部节点", size: 13, weight: .semibold),
            collapseTableButton,
            countPill,
            filterAllButton,
            filterValidButton,
            filterTestingButton,
            filterFailedButton,
            spacer(),
            nodeSearch,
            topNPill,
            selectTopNButton,
            selectShownButton,
            clearShownButton
        ], spacing: 5)
        tableToolbar.translatesAutoresizingMaskIntoConstraints = false
        tableToolbar.setClippingResistancePriority(.defaultLow, for: .horizontal)
        self.tableToolbarView = tableToolbar

        historyCountLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .bold)
        historyCountLabel.textColor = MultiPalette.accent
        let historyCountPill = MultiClearFrostedSurface(style: .clearPrimary, cornerRadius: 11, isCapsule: true)
        historyCountLabel.translatesAutoresizingMaskIntoConstraints = false
        historyCountPill.addSubview(historyCountLabel)
        NSLayoutConstraint.activate([
            historyCountLabel.leadingAnchor.constraint(equalTo: historyCountPill.leadingAnchor, constant: 9),
            historyCountLabel.trailingAnchor.constraint(equalTo: historyCountPill.trailingAnchor, constant: -9),
            historyCountLabel.centerYAnchor.constraint(equalTo: historyCountPill.centerYAnchor),
            historyCountPill.heightAnchor.constraint(equalToConstant: 22)
        ])

        historySearch.placeholderString = "搜索节点或订阅"
        historySearch.controlSize = .small
        historySearch.font = .systemFont(ofSize: 11.5)
        historySearch.widthAnchor.constraint(equalToConstant: 146).isActive = true

        let historyToolbar = row([
            label("长效优选榜", size: 13, weight: .semibold),
            historyCountPill,
            historyWin24hButton,
            historyWin7dButton,
            historyWin30dButton,
            historyWinPeakButton,
            makeCapsuleDivider(),
            historySelectAllButton,
            historyClearSelectionButton,
            spacer(),
            historySelectedOnlyButton,
            historySearch,
            clearHistoryButton
        ], spacing: 5)
        historyToolbar.translatesAutoresizingMaskIntoConstraints = false
        historyToolbar.setClippingResistancePriority(.defaultLow, for: .horizontal)
        historyToolbar.isHidden = true
        self.historyToolbarView = historyToolbar

        let tableHairline = divider()
        tableHairline.translatesAutoresizingMaskIntoConstraints = false

        resultTable.delegate = self; resultTable.dataSource = self
        resultTable.target = self; resultTable.doubleAction = #selector(doubleClickResultRow(_:))
        resultTable.onSpaceKey = { [weak self] in self?.toggleSelectedRowWithSpace() ?? false }
        resultTable.onCopyKey = { [weak self] in self?.copySelectedRowWithShortcut() ?? false }
        resultTable.onReturnKey = { [weak self] in self?.activateSelectedRowWithReturn() ?? false }
        resultTable.onEscapeKey = { [weak self] in self?.handleTableEscapeKey() ?? false }
        rowMenu.removeAllItems()
        rowMenu.autoenablesItems = false
        rowMenu.delegate = self
        func makeMenuItem(_ title: String, action: Selector, symbol: String) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
                item.image = img.withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
            }
            return item
        }
        rowMenuSwitchItem = makeMenuItem("立即切换至此节点", action: #selector(contextSwitchRow(_:)), symbol: "bolt.fill")
        rowMenuProbeItem = makeMenuItem("0 流量秒测此节点延迟", action: #selector(contextProbeRow(_:)), symbol: "waveform.path.ecg")
        rowMenuRetestItem = makeMenuItem("单独 20MiB 加压复测此节点", action: #selector(contextRetestRow(_:)), symbol: "arrow.clockwise")
        rowMenuCheckOnlyItem = makeMenuItem("仅勾选此节点", action: #selector(contextCheckOnlyRow(_:)), symbol: "checkmark.circle")
        rowMenuFilterProfileItem = makeMenuItem("仅筛选同订阅节点", action: #selector(contextFilterSameProfile(_:)), symbol: "line.3.horizontal.decrease.circle")
        rowMenuFilterRegionItem = makeMenuItem("仅筛选同地区节点", action: #selector(contextFilterSameRegion(_:)), symbol: "globe")
        rowMenuJumpLiveItem = makeMenuItem("在实时队列中查看", action: #selector(contextJumpToLiveRow(_:)), symbol: "arrow.uturn.left.circle")
        rowMenuCopyNameItem = makeMenuItem("复制节点名称", action: #selector(contextCopyNodeName(_:)), symbol: "doc.on.doc")
        rowMenuCopySummaryItem = makeMenuItem("复制测速摘要", action: #selector(contextCopyRowSummary(_:)), symbol: "list.bullet.rectangle")
        for item in [rowMenuSwitchItem, rowMenuProbeItem, rowMenuRetestItem, NSMenuItem.separator(),
                     rowMenuCheckOnlyItem, rowMenuFilterProfileItem, rowMenuFilterRegionItem, rowMenuJumpLiveItem,
                     NSMenuItem.separator(), rowMenuCopyNameItem, rowMenuCopySummaryItem] {
            rowMenu.addItem(item)
        }
        resultTable.menu = rowMenu
        resultTable.usesAlternatingRowBackgroundColors = false
        resultTable.backgroundColor = .clear
        resultTable.rowHeight = 34
        resultTable.intercellSpacing = NSSize(width: 6, height: 2)
        resultTable.allowsColumnReordering = false
        if #available(macOS 11.0, *) { resultTable.style = .plain }
        resultTable.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        addColumn(resultTable, "check", "测速", 36, minWidth: 32, maxWidth: 42, align: .center)
        addColumn(resultTable, "rank", "#", 42, minWidth: 36, maxWidth: 50, align: .center)
        addColumn(resultTable, "profile", "订阅", 116, minWidth: 84)
        addColumn(resultTable, "node", "节点名称", 210, minWidth: 140)
        addColumn(resultTable, "type", "协议", 76, minWidth: 66, maxWidth: 92, align: .center)
        addColumn(resultTable, "speed", "验证吞吐", 96, minWidth: 76, align: .right)
        addColumn(resultTable, "latency", "延迟", 68, minWidth: 54, align: .right)
        addColumn(resultTable, "failure", "失败率", 58, minWidth: 48, align: .right)
        addColumn(resultTable, "jitter", "抖动", 64, minWidth: 54, align: .right)
        addColumn(resultTable, "score", "综合评分", 98, minWidth: 84, align: .right)
        let resultsScroll = scroller(resultTable, height: 200, drawsBackground: false)
        resultsScroll.translatesAutoresizingMaskIntoConstraints = false

        emptyStateIconBadge.translatesAutoresizingMaskIntoConstraints = false
        emptyStateIconBadge.widthAnchor.constraint(equalToConstant: 40).isActive = true
        emptyStateIconBadge.heightAnchor.constraint(equalToConstant: 40).isActive = true
        emptyStateIconView.translatesAutoresizingMaskIntoConstraints = false
        emptyStateIconView.contentTintColor = MultiPalette.accent
        emptyStateIconView.setAccessibilityElement(false)
        emptyStateIconBadge.addSubview(emptyStateIconView)
        NSLayoutConstraint.activate([
            emptyStateIconView.centerXAnchor.constraint(equalTo: emptyStateIconBadge.centerXAnchor),
            emptyStateIconView.centerYAnchor.constraint(equalTo: emptyStateIconBadge.centerYAnchor)
        ])

        emptyStateLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        emptyStateLabel.textColor = MultiPalette.text
        emptyStateLabel.alignment = .center
        emptyStateLabel.maximumNumberOfLines = 2
        emptyStateLabel.lineBreakMode = .byWordWrapping

        emptyStateHintLabel.font = .systemFont(ofSize: 12, weight: .regular)
        emptyStateHintLabel.textColor = MultiPalette.muted
        emptyStateHintLabel.alignment = .center
        emptyStateHintLabel.maximumNumberOfLines = 2
        emptyStateHintLabel.lineBreakMode = .byWordWrapping

        emptyStatePrimaryButton.target = self; emptyStatePrimaryButton.action = #selector(emptyStatePrimaryPressed(_:))
        emptyStateSecondaryButton.target = self; emptyStateSecondaryButton.action = #selector(selectAllProfiles(_:))
        let emptyActionsRow = row([emptyStatePrimaryButton, emptyStateSecondaryButton], spacing: 8)
        emptyActionsRow.alignment = .centerY

        emptyStateStack = NSStackView(views: [emptyStateIconBadge, emptyStateLabel, emptyStateHintLabel, emptyActionsRow])
        emptyStateStack.orientation = .vertical
        emptyStateStack.alignment = .centerX
        emptyStateStack.spacing = 8
        emptyStateStack.setCustomSpacing(10, after: emptyStateIconBadge)
        emptyStateStack.setCustomSpacing(12, after: emptyStateHintLabel)
        emptyStateStack.translatesAutoresizingMaskIntoConstraints = false

        regionChipsStack.orientation = .horizontal
        regionChipsStack.alignment = .centerY
        regionChipsStack.spacing = 4
        regionChipsStack.setClippingResistancePriority(.defaultLow, for: .horizontal)

        funnelStepperLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        funnelStepperLabel.textColor = MultiPalette.accent
        funnelStepperLabel.isHidden = true
        funnelStepperLabel.setContentHuggingPriority(.required, for: .horizontal)

        regionStripHintLabel.font = .systemFont(ofSize: 11, weight: .regular)
        regionStripHintLabel.textColor = MultiPalette.muted
        regionStripHintLabel.lineBreakMode = .byTruncatingTail
        regionStripHintLabel.isHidden = true
        regionStripHintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let regionStrip = row([regionChipsStack, regionStripHintLabel, selectOnlyFilteredButton, spacer(), funnelStepperLabel, uncheckDeadButton, probeButton], spacing: 6)
        regionStrip.translatesAutoresizingMaskIntoConstraints = false
        regionStrip.setClippingResistancePriority(.defaultLow, for: .horizontal)
        regionStrip.isHidden = true
        self.regionStripView = regionStrip

        tableCard.addSubview(tableToolbar)
        tableCard.addSubview(historyToolbar)
        tableCard.addSubview(regionStrip)
        tableCard.addSubview(tableHairline)
        tableCard.addSubview(resultsScroll)
        tableCard.addSubview(emptyStateStack)
        let regionHeight = regionStrip.heightAnchor.constraint(equalToConstant: 0)
        let regionTop = regionStrip.topAnchor.constraint(equalTo: tableToolbar.bottomAnchor, constant: 0)
        self.regionStripHeightConstraint = regionHeight
        self.regionStripTopConstraint = regionTop
        NSLayoutConstraint.activate([
            tableToolbar.leadingAnchor.constraint(equalTo: tableCard.leadingAnchor, constant: 16),
            tableToolbar.trailingAnchor.constraint(equalTo: tableCard.trailingAnchor, constant: -16),
            tableToolbar.topAnchor.constraint(equalTo: tableCard.topAnchor, constant: 10),
            tableToolbar.heightAnchor.constraint(equalToConstant: 32),

            historyToolbar.leadingAnchor.constraint(equalTo: tableCard.leadingAnchor, constant: 16),
            historyToolbar.trailingAnchor.constraint(equalTo: tableCard.trailingAnchor, constant: -16),
            historyToolbar.topAnchor.constraint(equalTo: tableCard.topAnchor, constant: 10),
            historyToolbar.heightAnchor.constraint(equalToConstant: 32),

            regionStrip.leadingAnchor.constraint(equalTo: tableCard.leadingAnchor, constant: 16),
            regionStrip.trailingAnchor.constraint(equalTo: tableCard.trailingAnchor, constant: -16),
            regionTop,
            regionHeight,

            tableHairline.leadingAnchor.constraint(equalTo: tableCard.leadingAnchor, constant: 2),
            tableHairline.trailingAnchor.constraint(equalTo: tableCard.trailingAnchor, constant: -2),
            tableHairline.topAnchor.constraint(equalTo: regionStrip.bottomAnchor, constant: 6),

            resultsScroll.leadingAnchor.constraint(equalTo: tableCard.leadingAnchor, constant: 6),
            resultsScroll.trailingAnchor.constraint(equalTo: tableCard.trailingAnchor, constant: -6),
            resultsScroll.topAnchor.constraint(equalTo: tableHairline.bottomAnchor, constant: 2),
            resultsScroll.bottomAnchor.constraint(equalTo: tableCard.bottomAnchor, constant: -6),
            emptyStateStack.centerXAnchor.constraint(equalTo: resultsScroll.centerXAnchor),
            emptyStateStack.centerYAnchor.constraint(equalTo: resultsScroll.centerYAnchor),
            emptyStateStack.leadingAnchor.constraint(greaterThanOrEqualTo: resultsScroll.leadingAnchor, constant: 24),
            emptyStateStack.trailingAnchor.constraint(lessThanOrEqualTo: resultsScroll.trailingAnchor, constant: -24)
        ])

        // =========================================================================
        // 4. ORIGINAL BOTTOM STATUS AND ACTION BAR (Height: 54 pt)
        // =========================================================================
        let bottomDock = bottomDockSurface
        bottomDock.translatesAutoresizingMaskIntoConstraints = false

        status.font = .systemFont(ofSize: 11.5, weight: .medium)
        status.textColor = MultiPalette.text
        status.maximumNumberOfLines = 1
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        progressView.widthAnchor.constraint(equalToConstant: 168).isActive = true
        progressView.heightAnchor.constraint(equalToConstant: 16).isActive = true
        progressTextLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        progressTextLabel.textColor = MultiPalette.accent
        progressTextLabel.isHidden = true
        progressTextLabel.setContentHuggingPriority(.required, for: .horizontal)
        let bottomDockRow = row([
            symbolIcon("shield.lefthalf.filled", color: MultiPalette.success, size: 12),
            status,
            spacer(),
            progressTextLabel,
            progressView,
            hideToTrayButton,
            undoSwitchButton,
            switchResultButton
        ], spacing: 8)
        bottomDockRow.translatesAutoresizingMaskIntoConstraints = false
        bottomDock.addSubview(bottomDockRow)
        NSLayoutConstraint.activate([
            bottomDockRow.leadingAnchor.constraint(equalTo: bottomDock.leadingAnchor, constant: 14),
            bottomDockRow.trailingAnchor.constraint(equalTo: bottomDock.trailingAnchor, constant: -12),
            bottomDockRow.centerYAnchor.constraint(equalTo: bottomDock.centerYAnchor),
            bottomDock.heightAnchor.constraint(equalToConstant: 54)
        ])

        tunNoticeBanner.translatesAutoresizingMaskIntoConstraints = false
        tunNoticeBanner.isHidden = true
        tunNoticeLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        tunNoticeLabel.textColor = MultiPalette.warning
        tunNoticeLabel.maximumNumberOfLines = 1
        tunNoticeLabel.lineBreakMode = .byTruncatingTail
        let tunNoticeRow = row([symbolIcon("exclamationmark.triangle.fill", color: MultiPalette.warning, size: 12), tunNoticeLabel, spacer()], spacing: 7)
        tunNoticeRow.translatesAutoresizingMaskIntoConstraints = false
        tunNoticeBanner.addSubview(tunNoticeRow)
        NSLayoutConstraint.activate([
            tunNoticeRow.leadingAnchor.constraint(equalTo: tunNoticeBanner.leadingAnchor, constant: 12),
            tunNoticeRow.trailingAnchor.constraint(equalTo: tunNoticeBanner.trailingAnchor, constant: -12),
            tunNoticeRow.centerYAnchor.constraint(equalTo: tunNoticeBanner.centerYAnchor)
        ])
        let tunHeight = tunNoticeBanner.heightAnchor.constraint(equalToConstant: 0)
        tunBannerHeightConstraint = tunHeight
        let tunTop = tunNoticeBanner.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 0)
        tunBannerTopConstraint = tunTop

        // =========================================================================
        // 3.5 TOP-5 RECOMMENDATION CARDS DECK (Default Calm Home View)
        // =========================================================================
        recommendDeckSurface.translatesAutoresizingMaskIntoConstraints = false
        recommendTitleLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        recommendTitleLabel.textColor = MultiPalette.text
        recommendSummaryLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        recommendSummaryLabel.textColor = MultiPalette.accent
        let recommendSummaryPill = MultiClearFrostedSurface(style: .clearPrimary, cornerRadius: 11, isCapsule: true)
        recommendSummaryLabel.translatesAutoresizingMaskIntoConstraints = false
        recommendSummaryPill.addSubview(recommendSummaryLabel)
        NSLayoutConstraint.activate([
            recommendSummaryLabel.leadingAnchor.constraint(equalTo: recommendSummaryPill.leadingAnchor, constant: 10),
            recommendSummaryLabel.trailingAnchor.constraint(equalTo: recommendSummaryPill.trailingAnchor, constant: -10),
            recommendSummaryLabel.centerYAnchor.constraint(equalTo: recommendSummaryPill.centerYAnchor),
            recommendSummaryPill.heightAnchor.constraint(equalToConstant: 22)
        ])
        let recommendHeaderRow = row([
            recommendTitleLabel,
            recommendSummaryPill,
            spacer(),
            recommendProbeButton,
            expandTableButton
        ], spacing: 8)
        recommendHeaderRow.translatesAutoresizingMaskIntoConstraints = false

        let recommendTopDivider = divider()
        recommendTopDivider.translatesAutoresizingMaskIntoConstraints = false

        recommendCardsStack.orientation = .vertical
        recommendCardsStack.alignment = .leading
        recommendCardsStack.spacing = 8
        recommendCardsStack.translatesAutoresizingMaskIntoConstraints = false

        let recommendScroll = NSScrollView()
        recommendScroll.drawsBackground = false
        recommendScroll.borderType = .noBorder
        recommendScroll.hasVerticalScroller = true
        recommendScroll.autohidesScrollers = true
        recommendScroll.translatesAutoresizingMaskIntoConstraints = false
        let flippedDoc = MultiFlippedClipDocView()
        flippedDoc.translatesAutoresizingMaskIntoConstraints = false
        flippedDoc.addSubview(recommendCardsStack)
        recommendScroll.documentView = flippedDoc
        NSLayoutConstraint.activate([
            recommendCardsStack.leadingAnchor.constraint(equalTo: flippedDoc.leadingAnchor, constant: 14),
            recommendCardsStack.trailingAnchor.constraint(equalTo: flippedDoc.trailingAnchor, constant: -14),
            recommendCardsStack.topAnchor.constraint(equalTo: flippedDoc.topAnchor, constant: 10),
            recommendCardsStack.bottomAnchor.constraint(equalTo: flippedDoc.bottomAnchor, constant: -10),
            flippedDoc.widthAnchor.constraint(equalTo: recommendScroll.contentView.widthAnchor)
        ])

        let recommendFooterDivider = divider()
        recommendFooterDivider.translatesAutoresizingMaskIntoConstraints = false
        recommendFooterButton.translatesAutoresizingMaskIntoConstraints = false

        recommendDeckSurface.addSubview(recommendHeaderRow)
        recommendDeckSurface.addSubview(recommendTopDivider)
        recommendDeckSurface.addSubview(recommendScroll)
        recommendDeckSurface.addSubview(recommendFooterDivider)
        recommendDeckSurface.addSubview(recommendFooterButton)
        NSLayoutConstraint.activate([
            recommendHeaderRow.leadingAnchor.constraint(equalTo: recommendDeckSurface.leadingAnchor, constant: 16),
            recommendHeaderRow.trailingAnchor.constraint(equalTo: recommendDeckSurface.trailingAnchor, constant: -16),
            recommendHeaderRow.topAnchor.constraint(equalTo: recommendDeckSurface.topAnchor, constant: 10),
            recommendHeaderRow.heightAnchor.constraint(equalToConstant: 30),

            recommendTopDivider.leadingAnchor.constraint(equalTo: recommendDeckSurface.leadingAnchor, constant: 2),
            recommendTopDivider.trailingAnchor.constraint(equalTo: recommendDeckSurface.trailingAnchor, constant: -2),
            recommendTopDivider.topAnchor.constraint(equalTo: recommendHeaderRow.bottomAnchor, constant: 8),

            recommendScroll.leadingAnchor.constraint(equalTo: recommendDeckSurface.leadingAnchor, constant: 2),
            recommendScroll.trailingAnchor.constraint(equalTo: recommendDeckSurface.trailingAnchor, constant: -2),
            recommendScroll.topAnchor.constraint(equalTo: recommendTopDivider.bottomAnchor, constant: 2),
            recommendScroll.bottomAnchor.constraint(equalTo: recommendFooterDivider.topAnchor, constant: -2),

            recommendFooterDivider.leadingAnchor.constraint(equalTo: recommendDeckSurface.leadingAnchor, constant: 2),
            recommendFooterDivider.trailingAnchor.constraint(equalTo: recommendDeckSurface.trailingAnchor, constant: -2),
            recommendFooterDivider.bottomAnchor.constraint(equalTo: recommendFooterButton.topAnchor, constant: -4),

            recommendFooterButton.centerXAnchor.constraint(equalTo: recommendDeckSurface.centerXAnchor),
            recommendFooterButton.bottomAnchor.constraint(equalTo: recommendDeckSurface.bottomAnchor, constant: -6)
        ])

        let drawerHeight = advancedDrawerSurface.heightAnchor.constraint(equalToConstant: advancedDrawerExpanded ? 78 : 0)
        advancedDrawerHeightConstraint = drawerHeight
        let drawerTop = advancedDrawerSurface.topAnchor.constraint(equalTo: topDeck.bottomAnchor, constant: advancedDrawerExpanded ? 8 : 0)
        advancedDrawerTopConstraint = drawerTop
        advancedDrawerSurface.isHidden = !advancedDrawerExpanded
        trafficEstimate.isHidden = !advancedDrawerExpanded

        for v in [topBar, tunNoticeBanner, topDeck, advancedDrawerSurface, recommendDeckSurface, tableCard, bottomDock] {
            rootCanvas.addSubview(v)
        }
        NSLayoutConstraint.activate([
            topBar.leadingAnchor.constraint(equalTo: rootCanvas.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: rootCanvas.trailingAnchor),
            topBar.topAnchor.constraint(equalTo: rootCanvas.topAnchor),

            tunNoticeBanner.leadingAnchor.constraint(equalTo: rootCanvas.leadingAnchor, constant: 24),
            tunNoticeBanner.trailingAnchor.constraint(equalTo: rootCanvas.trailingAnchor, constant: -24),
            tunTop,
            tunHeight,

            topDeck.leadingAnchor.constraint(equalTo: rootCanvas.leadingAnchor, constant: 24),
            topDeck.trailingAnchor.constraint(equalTo: rootCanvas.trailingAnchor, constant: -24),
            topDeck.topAnchor.constraint(equalTo: tunNoticeBanner.bottomAnchor, constant: 4),

            advancedDrawerSurface.leadingAnchor.constraint(equalTo: rootCanvas.leadingAnchor, constant: 24),
            advancedDrawerSurface.trailingAnchor.constraint(equalTo: rootCanvas.trailingAnchor, constant: -24),
            drawerTop,
            drawerHeight,

            recommendDeckSurface.leadingAnchor.constraint(equalTo: rootCanvas.leadingAnchor, constant: 24),
            recommendDeckSurface.trailingAnchor.constraint(equalTo: rootCanvas.trailingAnchor, constant: -24),
            recommendDeckSurface.topAnchor.constraint(equalTo: advancedDrawerSurface.bottomAnchor, constant: 10),
            recommendDeckSurface.bottomAnchor.constraint(equalTo: bottomDock.topAnchor, constant: -10),

            tableCard.leadingAnchor.constraint(equalTo: rootCanvas.leadingAnchor, constant: 24),
            tableCard.trailingAnchor.constraint(equalTo: rootCanvas.trailingAnchor, constant: -24),
            tableCard.topAnchor.constraint(equalTo: advancedDrawerSurface.bottomAnchor, constant: 10),
            tableCard.bottomAnchor.constraint(equalTo: bottomDock.topAnchor, constant: -10),

            bottomDock.leadingAnchor.constraint(equalTo: rootCanvas.leadingAnchor, constant: 24),
            bottomDock.trailingAnchor.constraint(equalTo: rootCanvas.trailingAnchor, constant: -24),
            bottomDock.bottomAnchor.constraint(equalTo: rootCanvas.bottomAnchor, constant: -14)
        ])
#if !MULTI_UI_TEST
        restoreErgonomicPreferences()
#endif
        updateControls()
        updateCompactLayout()
    }
#if !MULTI_UI_TEST
    private func restoreErgonomicPreferences() {
        isRestoringPreferences = true
        defer { isRestoringPreferences = false }
        let defaults = UserDefaults.standard
        if let p = defaults.string(forKey: Self.prefParallelKey),
           let v = Int(p), (1...10).contains(v) {
            parallelBox.stringValue = "\(v)"
        }
        if defaults.object(forKey: Self.prefSizeIndexKey) != nil {
            let idx = defaults.integer(forKey: Self.prefSizeIndexKey)
            if sizeValues.indices.contains(idx) { sizePopup.selectItem(at: idx) }
        }
        if defaults.object(forKey: Self.prefModeIndexKey) != nil {
            let idx = defaults.integer(forKey: Self.prefModeIndexKey)
            if (0...1).contains(idx) { modePopup.selectItem(at: idx) }
        }
        if defaults.object(forKey: Self.prefIntervalIndexKey) != nil {
            let idx = defaults.integer(forKey: Self.prefIntervalIndexKey)
            if intervals.indices.contains(idx) { intervalPopup.selectItem(at: idx) }
        }
        if defaults.object(forKey: Self.prefPatrolQuotaIndexKey) != nil {
            let idx = defaults.integer(forKey: Self.prefPatrolQuotaIndexKey)
            if patrolQuotaBytesValues.indices.contains(idx) { patrolQuotaPopup.selectItem(at: idx) }
        }
        if defaults.object(forKey: Self.prefPatrolAutoSwitchKey) != nil {
            patrolAutoSwitch.state = defaults.bool(forKey: Self.prefPatrolAutoSwitchKey) ? .on : .off
        }
        if let topN = defaults.string(forKey: Self.prefTopNKey),
           let v = Int(topN), (1...2000).contains(v) {
            topNBox.stringValue = "\(v)"
        }
    }
    private func saveErgonomicPreferences() {
        guard !isRestoringPreferences, !isApplyingPresetOverride else { return }
        let defaults = UserDefaults.standard
        let trimmedParallel = parallelBox.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if let v = Int(trimmedParallel), (1...10).contains(v) {
            defaults.set("\(v)", forKey: Self.prefParallelKey)
        }
        if sizeValues.indices.contains(sizePopup.indexOfSelectedItem) {
            defaults.set(sizePopup.indexOfSelectedItem, forKey: Self.prefSizeIndexKey)
        }
        if (0...1).contains(modePopup.indexOfSelectedItem) {
            defaults.set(modePopup.indexOfSelectedItem, forKey: Self.prefModeIndexKey)
        }
        if intervals.indices.contains(intervalPopup.indexOfSelectedItem) {
            defaults.set(intervalPopup.indexOfSelectedItem, forKey: Self.prefIntervalIndexKey)
        }
        if patrolQuotaBytesValues.indices.contains(patrolQuotaPopup.indexOfSelectedItem) {
            defaults.set(patrolQuotaPopup.indexOfSelectedItem, forKey: Self.prefPatrolQuotaIndexKey)
        }
        defaults.set(patrolAutoSwitch.state == .on, forKey: Self.prefPatrolAutoSwitchKey)
        let trimmedTopN = topNBox.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if let v = Int(trimmedTopN), (1...2000).contains(v) {
            defaults.set("\(v)", forKey: Self.prefTopNKey)
        }
        defaults.set(dedupEnabled, forKey: Self.prefDedupEnabledKey)
        defaults.set(speedPreset.rawValue, forKey: Self.prefSpeedPresetKey)
        defaults.set(showFullNodeTable, forKey: Self.prefShowFullTableKey)
        defaults.set(advancedDrawerExpanded, forKey: Self.prefAdvancedDrawerKey)
    }
#endif
    private func cancelLaunchChecks() {
        launchCheckAuthorization?.revoke(); launchCheckAuthorization = nil
        launchChecks.cancelAll()
    }
    private func disarm(_ reason: String? = nil) {
        let wasArmed = schedule.isArmed
        schedule.disarm(); armedBatch = nil; armedSwitch = nil
        if activeRunKind != .patrol { switchAuthorization?.revoke() }
        if runScheduled && activeRunKind == .normal {
            cancelLaunchChecks()
            // A passed check may already be queued at the runner or worker.
            // Revoke it now; an OS spawn past its final guard is still non-atomic.
            runner?.cancel()
        }
        scheduleButton.title = "启用定时"
        scheduleStatus.stringValue = "定时未启用 · 支持托盘后台"
        scheduleStatus.toolTip = "定时未启用（支持托盘后台运行；退出应用后停止）"
        if wasArmed, let reason = reason { status.stringValue = reason }
    }

    private func disarmActiveSchedule(_ reason: String? = nil) {
        if activeRunKind == .patrol { disarmPatrol(reason) } else { disarm(reason) }
    }

    private func disarmPatrol(_ reason: String? = nil) {
        let wasArmed = patrolSchedule.isArmed
        patrolSchedule.disarm(); patrolArmedBatch = nil
        if runScheduled && activeRunKind == .patrol {
            cancelLaunchChecks()
            runner?.cancel()
        }
        patrolButton.title = "开启巡检"
        updatePatrolStatusText()
        if wasArmed, let reason = reason { status.stringValue = reason }
    }

    private var currentPatrolQuotaBytes: Int {
        let idx = patrolQuotaPopup.indexOfSelectedItem
        return patrolQuotaBytesValues.indices.contains(idx) ? patrolQuotaBytesValues[idx] : patrolQuotaBytesValues[1]
    }

    private var currentPatrolIntervalSeconds: TimeInterval {
        let idx = patrolQuotaPopup.indexOfSelectedItem
        return idx >= 2 ? 1800 : 3600
    }

    private var currentPatrolMaxPerTick: Int {
        let idx = patrolQuotaPopup.indexOfSelectedItem
        return patrolMaxNodesPerTickValues.indices.contains(idx) ? patrolMaxNodesPerTickValues[idx] : patrolMaxNodesPerTickValues[1]
    }

    private func updatePatrolStatusText() {
        let quotaMiB = currentPatrolQuotaBytes / 1_048_576
        let usedMiB = Int(ceil(Double(cachedPatrolBytesToday) / 1_048_576.0))
        let narrow = (window?.contentView?.bounds.width ?? 1240) < 1180
        if patrolSchedule.isArmed, let nextFire = patrolSchedule.nextFire {
            let remaining = max(0, Int(ceil(nextFire.timeIntervalSince(TestSchedule.monotonicNow()))))
            let mins = remaining / 60
            let secs = remaining % 60
            patrolStatusLabel.stringValue = narrow
                ? String(format: "%02d:%02d · %d/%dM", mins, secs, usedMiB, quotaMiB)
                : String(format: "巡检 %02d:%02d · 今日 %d/%d MiB", mins, secs, usedMiB, quotaMiB)
            patrolStatusLabel.textColor = MultiPalette.accent
        } else if patrolSchedule.isArmed {
            patrolStatusLabel.stringValue = narrow
                ? "\(usedMiB)/\(quotaMiB) MiB"
                : "巡检已启用 · 今日 \(usedMiB)/\(quotaMiB) MiB"
            patrolStatusLabel.textColor = MultiPalette.accent
        } else {
            let suffix = narrow
                ? "\(usedMiB)/\(quotaMiB) MiB"
                : (patrolLastSummaryText.isEmpty ? "今日 \(usedMiB)/\(quotaMiB) MiB" : patrolLastSummaryText)
            patrolStatusLabel.stringValue = suffix
            patrolStatusLabel.textColor = MultiPalette.muted
        }
        let patrolHelp = buildPatrolToolTip()
        patrolButton.toolTip = patrolHelp
        patrolQuotaPopup.toolTip = patrolHelp
        patrolAutoSwitch.toolTip = patrolHelp
        patrolInfoButton.toolTip = patrolHelp
        patrolStatusLabel.toolTip = patrolHelp
        healthStatusLabel.stringValue = healthProbeStatusText
        healthStatusLabel.textColor = healthProbeStatusColor
    }
    func buildPatrolToolTip() -> String {
        let quotaMiB = currentPatrolQuotaBytes / 1_048_576
        let usedMiB = Int(ceil(Double(cachedPatrolBytesToday) / 1_048_576.0))
        let intervalMin = Int(currentPatrolIntervalSeconds / 60)
        let batchCap = currentPatrolMaxPerTick
        let nightCap = max(2, batchCap / 2)
        let peakReserveMiB = max(1, quotaMiB / 4)
        let autoModeLine = patrolAutoSwitch.state == .on
            ? "已开启「自动切优」：长效分领先 ≥5 分且满 15 分钟冷却自动切优，当前节点连续 2 次探测异常先验活候选再秒切自愈。"
            : "当前仅测速记分（不会自动切换）；勾选「自动切优」即可启用防抖切优与断线秒切自愈。"
        let stateLine = patrolStatusLabel.stringValue
        return """
        智能巡检（后台低干扰积累长效评分与托管切优）
        • 按配额自动配速：每 \(intervalMin) 分钟以 2 并发抽测最多 \(batchCap) 节点（深夜 01:00–07:00 减半至 \(nightCap) 节点，每节点 1 MiB / 2 流），结果归档至「长效优选榜」。
        • 智能轮换挑点：健康扣分旗舰 5 分钟快复核 + 合格守擂 90 分钟轮换（晚高峰 45 分钟且首轮直测）+ 多订阅轮询冷启动与潜力节点快速毕业。
        • 死节点退避与晚高峰保护：连续失败节点严格退避 2~24 小时不重复探测（失败仅计 ≤256 KiB）；20:00 前预留 25%（约 \(peakReserveMiB) MiB）供晚高峰及夜间采样。
        • \(autoModeLine) 绝不改动节点勾选，支持托盘后台运行。
        当前状态：\(stateLine)（今日 \(usedMiB)/\(quotaMiB) MiB）
        """
    }
    @objc private func toggleShortcutsPopover(_ sender: Any?) {
        if let existing = shortcutsPopover, existing.isShown {
            existing.performClose(sender)
            return
        }
        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = !MultiPalette.reducesMotion
        let vc = NSViewController()
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 344, height: 292))
        let titleLbl = label("键盘快捷键速查", size: 13, weight: .semibold, color: MultiPalette.text)
        let rowsData: [(String, String)] = [
            ("⌘⇧P", "0 流量秒测延迟（快速排清死节点）"),
            ("⌘⇧L", "智能两段 / 三段优选"),
            ("⌘↩", "开始测速所有已勾选节点"),
            ("⌘.", "停止当前测速或探活"),
            ("⌘F", "聚焦节点搜索框（支持空格多关键词）"),
            ("⌘J", "定位并高亮当前正在使用的节点"),
            ("⌘1 / ⌘2", "切换「实时测速」与「长效优选」"),
            ("Space / ↩", "勾选当前行 / 切换至当前选中节点"),
            ("Esc", "清除当前搜索、地区或状态筛选"),
            ("⌘⇧E / ⌘⇧C", "导出 TSV 文件 / 复制 TSV 到剪贴板"),
            ("⌥ 点击订阅", "独选单个订阅（再次 ⌥ 点击恢复全选）")
        ]
        var stackItems: [NSView] = [titleLbl]
        for (keys, desc) in rowsData {
            let kLbl = NSTextField(labelWithString: keys)
            kLbl.font = .monospacedSystemFont(ofSize: 11, weight: .semibold)
            kLbl.textColor = MultiPalette.accent
            kLbl.widthAnchor.constraint(equalToConstant: 78).isActive = true
            let dLbl = label(desc, size: 11.5, weight: .regular, color: MultiPalette.muted)
            stackItems.append(row([kLbl, dLbl, spacer()], spacing: 8))
        }
        let stack = NSStackView(views: stackItems)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            stack.widthAnchor.constraint(equalToConstant: 316)
        ])
        root.layoutSubtreeIfNeeded()
        pop.contentSize = NSSize(width: 344, height: max(220, stack.fittingSize.height + 24))
        vc.view = root
        pop.contentViewController = vc
        patrolInfoPopover?.close(); patrolInfoPopover = nil
        shortcutsPopover = pop
        let anchor: NSView = (sender as? NSView) ?? copyButton
        if anchor.window != nil {
            pop.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        }
    }

    @objc private func jumpToActiveClashNode(_ sender: Any?) {
        guard !closed, !busy else { return }
        guard let activeId = activeClashNodeIdentity() else {
            status.stringValue = "当前策略组未检测到活跃节点，请先刷新策略组。"
            return
        }
        let activeNodeStr = String(decoding: activeId.node, as: UTF8.self)
        let activeDisplay = multiDisplayNodeName(activeNodeStr)
        if viewMode == .history {
            let targetKey = TelemetryIdentity(profile: activeId.profile, node: activeId.node)
            var visIdx = historyVisibleIndices.firstIndex { historySummaries[$0].identity == targetKey }
            if visIdx == nil, historySummaries.contains(where: { $0.identity == targetKey }) {
                historySearch.stringValue = ""
                historyRegionFilter = nil
                historySelectedOnly = false
                reloadVisibleHistoryRows()
                updateControls()
                visIdx = historyVisibleIndices.firstIndex { historySummaries[$0].identity == targetKey }
            }
            guard let rowIdx = visIdx else {
                status.stringValue = "长效优选榜（\(historyWindow.title)）中暂无当前节点「\(activeDisplay)」的记录。"
                return
            }
            resultTable.selectRowIndexes(IndexSet(integer: rowIdx), byExtendingSelection: false)
            resultTable.scrollRowToVisible(rowIdx)
            (resultTable.rowView(atRow: rowIdx, makeIfNecessary: false) as? MultiResultRowView)?.triggerFlash(success: true)
            updateHistoryChampionCard()
            status.stringValue = "已定位到当前使用节点：\(activeDisplay)。"
            return
        }
        var visIdx = visibleRows.firstIndex { rows[$0].identity == activeId }
        if visIdx == nil, rows.contains(where: { $0.identity == activeId }) {
            nodeSearch.stringValue = ""
            activeRegionFilter = nil
            statusFilter = .all
            reloadVisibleRows(preserving: activeId)
            updateControls()
            visIdx = visibleRows.firstIndex { rows[$0].identity == activeId }
        }
        guard let rowIdx = visIdx else {
            status.stringValue = "当前使用节点「\(activeDisplay)」不在已勾选订阅中。"
            return
        }
        resultTable.selectRowIndexes(IndexSet(integer: rowIdx), byExtendingSelection: false)
        resultTable.scrollRowToVisible(rowIdx)
        (resultTable.rowView(atRow: rowIdx, makeIfNecessary: false) as? MultiResultRowView)?.triggerFlash(success: true)
        updateChampionCard()
        status.stringValue = "已定位到当前使用节点：\(activeDisplay)。"
    }

    private func activateSelectedRowWithReturn() -> Bool {
        guard !busy, !groupRefreshInFlight, !closed else { return false }
        let selectedRow = resultTable.selectedRow
        let valid = (viewMode == .history) ? historyVisibleIndices.indices.contains(selectedRow) : visibleRows.indices.contains(selectedRow)
        guard selectedRow >= 0, valid else { return false }
        switchSelectedResult(nil)
        return true
    }

    private func handleTableEscapeKey() -> Bool {
        guard !busy, !closed else { return false }
        if viewMode == .history {
            let hasFilter = !historySearch.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                historyRegionFilter != nil || historySelectedOnly
            guard hasFilter else { return false }
            historySearch.stringValue = ""
            historyRegionFilter = nil
            historySelectedOnly = false
            reloadVisibleHistoryRows()
            updateControls()
            status.stringValue = "已重置长效优选榜筛选条件。"
            return true
        }
        let hasFilter = !nodeSearch.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            activeRegionFilter != nil || statusFilter != .all
        guard hasFilter else { return false }
        nodeSearch.stringValue = ""
        activeRegionFilter = nil
        statusFilter = .all
        reloadVisibleRows()
        updateControls()
        status.stringValue = "已重置搜索、地区与状态筛选。"
        return true
    }

    @objc private func togglePatrolInfoPopover(_ sender: Any?) {
        if let existing = patrolInfoPopover, existing.isShown {
            existing.performClose(sender)
            return
        }
        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = !MultiPalette.reducesMotion
        let vc = NSViewController()
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 356, height: 260))
        let quotaMiB = currentPatrolQuotaBytes / 1_048_576
        let usedMiB = Int(ceil(Double(cachedPatrolBytesToday) / 1_048_576.0))
        let intervalMin = Int(currentPatrolIntervalSeconds / 60)
        let batchCap = currentPatrolMaxPerTick
        let nightCap = max(2, batchCap / 2)
        let peakReserveMiB = max(1, quotaMiB / 4)
        let titleLbl = label("智能巡检功能说明", size: 13, weight: .semibold, color: MultiPalette.text)
        let subLbl = label("每 \(intervalMin) 分钟最多 \(batchCap) 节点 · 今日 \(usedMiB)/\(quotaMiB) MiB（晚高峰预留 \(peakReserveMiB) MiB）", size: 11, weight: .medium, color: MultiPalette.accent)
        subLbl.lineBreakMode = .byTruncatingTail
        let bullets = [
            "• 全天均衡配速：按日配额自动控速（深夜 01:00–07:00 减半至 \(nightCap) 节点），20:00 前预留 25% 给晚高峰采样，避免通宵或午前耗尽预算。",
            "• 守擂轮换与冷启动：健康扣分旗舰 5 分钟快复核；合格主力 90 分钟轮换（晚高峰 45 分钟）；多订阅交错探索并优先助推 1–2 样本潜力节点达标。",
            "• 死节点严格退避：连续失败节点自动跳过 2~24 小时指数退避窗口，失败探针仅计低额防空转成本（≤256 KiB）。",
            "• 可选托管切优与断线秒切：勾选「自动切优」后，仅当新节点 24h+7d 综合分领先 ≥5 分且满 15 分钟冷却才自动切优（当前节点退化则直通）；60 秒活跃探测连败 2 次将先验活备选再秒切自愈。"
        ]
        var items: [NSView] = [titleLbl, subLbl]
        for line in bullets {
            let f = NSTextField(wrappingLabelWithString: line)
            f.font = .systemFont(ofSize: 11.5, weight: .regular)
            f.textColor = MultiPalette.text
            f.maximumNumberOfLines = 0
            f.preferredMaxLayoutWidth = 328
            items.append(f)
        }
        let logTitle = label("最近托管动态", size: 11.5, weight: .semibold, color: MultiPalette.accent)
        items.append(logTitle)
        let recent = Array(autopilotEventLog.events.prefix(5))
        if recent.isEmpty {
            let emptyLog = label("暂无自动切换、秒切或秒扫记录", size: 11, weight: .regular, color: MultiPalette.muted)
            items.append(emptyLog)
        } else {
            let fmt = DateFormatter()
            fmt.dateFormat = "HH:mm:ss"
            for ev in recent {
                let ts = fmt.string(from: Date(timeIntervalSince1970: ev.timestamp))
                let line = NSTextField(wrappingLabelWithString: "[\(ts)] \(ev.summary)")
                line.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
                line.textColor = ev.kind == "offline_guard" ? MultiPalette.warning : (ev.kind == "failover" ? MultiPalette.danger : MultiPalette.muted)
                line.maximumNumberOfLines = 0
                line.preferredMaxLayoutWidth = 328
                items.append(line)
            }
        }
        let stack = NSStackView(views: items)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12)
        ])
        root.layoutSubtreeIfNeeded()
        vc.view = root
        pop.contentViewController = vc
        pop.contentSize = NSSize(width: 356, height: max(200, stack.fittingSize.height + 24))
        shortcutsPopover?.close(); shortcutsPopover = nil
        patrolInfoPopover = pop
#if !MULTI_UI_TEST
        if patrolInfoButton.window != nil {
            pop.show(relativeTo: patrolInfoButton.bounds, of: patrolInfoButton, preferredEdge: .maxY)
        }
#endif
    }
    @objc private func configurationChanged(_ sender: Any?) {
#if !MULTI_UI_TEST
        saveErgonomicPreferences()
#endif
        pendingWinner = nil; pendingManual = nil; manualSwitchDisarmedSchedule = false
        disarm("选项已变化，定时已停止。")
        updateControls()
    }
    func controlTextDidChange(_ obj: Notification) { configurationChanged(nil) }
    func comboBoxSelectionDidChange(_ notification: Notification) { configurationChanged(nil) }
    @objc private func refresh(_ sender: Any?) { refresh(preservingPending: false) }
    private func refresh(preservingPending: Bool) {
        guard !busy, !closed else { return }
        if !preservingPending {
            pendingWinner = nil; pendingManual = nil; manualSwitchDisarmedSchedule = false
        }
        nodeSelection = nil; selectionPreview = nil; previewFailureReason = nil
        rows = []; visibleRows = []; resultTable.deselectAll(nil); resultTable.reloadData(); invalidateGroups()
        disarm("订阅已刷新，定时已停止。"); disarmPatrol("订阅已刷新，智能巡检已停止。")
        busy = true; updateControls(); status.stringValue = "正在读取订阅列表…"
        let root = self.root
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = try? ProfileRegistry.options(root: root)
            let detectedTun = ProfileRegistry.readTunEnabled(root: root)
            DispatchQueue.main.async { [weak self] in
                guard let self = self, !self.closed else { return }
                self.busy = false
                self.updateTunNoticeBanner(detectedTun == true)
                if let result = result {
                    self.registry = result; self.selected = self.selected.intersection(Set(result.map(\.id)))
                    if !self.hasAppliedInitialProfileSelection {
                        self.hasAppliedInitialProfileSelection = true
                        if self.selected.isEmpty {
                            self.selected = self.defaultInitialProfileSelection(from: result)
                        }
                    }
                    self.status.stringValue = result.isEmpty ? "没有可用的本地订阅。" : "请选择订阅。测试前会重新验证内容。"
                } else {
                    self.registry = []; self.selected = []; self.status.stringValue = "无法安全读取订阅列表，请检查后刷新。"
                }
                self.profileTable.reloadData(); self.updateControls()
                if !self.selected.isEmpty { self.loadNodePreview() }
            }
        }
    }
    func defaultInitialProfileSelection(from options: [ProfileOption]) -> Set<Data> {
        if let current = options.first(where: { $0.isCurrent }) {
            return [current.id]
        }
        if let first = options.first {
            return [first.id]
        }
        return []
    }
    func updateTunNoticeBanner(_ enabled: Bool) {
        tunEnabled = enabled
        tunNoticeBanner.isHidden = !enabled
        tunBannerHeightConstraint?.constant = enabled ? 30 : 0
        tunBannerTopConstraint?.constant = enabled ? 4 : 0
        tunNoticeBanner.needsDisplay = true
    }
    @objc private func focusSearchField(_ sender: Any?) {
        guard window != nil else { return }
        if viewMode == .history {
            window.makeFirstResponder(historySearch)
            historySearch.selectText(nil)
        } else {
            if !showFullNodeTable {
                showFullNodeTable = true
                updateControls()
            }
            if nodeSearch.isEnabled {
                window.makeFirstResponder(nodeSearch)
                nodeSearch.selectText(nil)
            }
        }
    }

    private func recomputeDedupMetadata() {
        let currentProfileID = registry.first(where: { $0.isCurrent })?.id
        let activeID = activeClashNodeIdentity()
        let result = multiComputeEndpointDedup(
            rows: rows,
            currentProfileID: currentProfileID,
            activeIdentity: activeID,
            shortProfileName: { [weak self] pid, fallback in
                self?.compactProfileName(forProfileID: pid, fallbackName: fallback) ?? fallback
            }
        )
        currentDedup = result
        for i in rows.indices {
            let id = rows[i].identity
            rows[i].duplicateCount = result.duplicateCountByID[id] ?? 1
            rows[i].duplicateSources = result.duplicateSourcesByID[id] ?? []
        }
    }

    private func cacheRowTelemetry(_ row: MultiRow) {
        let snapshot = MultiCachedNodeTelemetry(
            measurement: row.measurement,
            state: row.state,
            stage1Score: row.stage1Score,
            probeLatencyMs: row.probeLatencyMs,
            probeJitterMs: row.probeJitterMs,
            probeHeadAttempts: row.probeHeadAttempts,
            probeHeadSuccesses: row.probeHeadSuccesses,
            probeAlive: row.probeAlive,
            probeNodeType: row.probeNodeType,
            testedAt: row.testedAt ?? Date()
        )
        sessionRowCache[row.identity] = snapshot
        if let ep = row.endpointHash, !ep.isEmpty {
            sessionEndpointCache[ep] = snapshot
        }
    }

    private func rehydrateSessionCache(into list: inout [MultiRow]) -> Int {
        var restored = 0
        for i in list.indices {
            let cached = sessionRowCache[list[i].identity] ??
                (dedupEnabled ? list[i].endpointHash.flatMap { sessionEndpointCache[$0] } : nil)
            guard let c = cached else { continue }
            list[i].measurement = c.measurement
            list[i].state = c.state
            list[i].stage1Score = c.stage1Score
            list[i].probeLatencyMs = c.probeLatencyMs
            list[i].probeJitterMs = c.probeJitterMs
            list[i].probeHeadAttempts = c.probeHeadAttempts
            list[i].probeHeadSuccesses = c.probeHeadSuccesses
            list[i].probeAlive = c.probeAlive
            list[i].probeNodeType = c.probeNodeType
            list[i].testedAt = c.testedAt
            restored += 1
        }
        return restored
    }

    private func activeScopeRows() -> [MultiRow] {
        guard dedupEnabled && !currentDedup.hiddenIDs.isEmpty else { return rows }
        return rows.filter { !currentDedup.hiddenIDs.contains($0.identity) }
    }

    @objc private func toggleDedupPressed(_ sender: Any?) {
        guard !busy else { return }
        dedupEnabled.toggle()
#if !MULTI_UI_TEST
        UserDefaults.standard.set(dedupEnabled, forKey: Self.prefDedupEnabledKey)
#endif
        recomputeDedupMetadata()
        if !rows.isEmpty {
            let hidden = dedupEnabled ? currentDedup.hiddenIDs : []
            if dedupEnabled {
                if var sel = nodeSelection {
                    sel.subtract(hidden)
                    if sel.isEmpty { sel = multiDefaultNodeSelection(rows, hiddenIdentities: hidden) }
                    nodeSelection = sel
                }
            } else {
                nodeSelection = multiDefaultNodeSelection(rows, hiddenIdentities: [])
            }
            if !dedupEnabled {
                _ = rehydrateSessionCache(into: &rows)
            }
            reloadVisibleRows()
            status.stringValue = dedupEnabled
                ? "已开启跨订阅去重：\(rows.count) 个节点合并为 \(activeScopeRows().count) 个独立节点（省去 \(currentDedup.hiddenDuplicateCount) 个重复节点）。"
                : "已关闭去重：显示全部 \(rows.count) 个原始节点。"
        }
        updateControls()
    }

    @objc private func toggleAdvancedDrawerPressed(_ sender: Any?) {
        advancedDrawerExpanded.toggle()
#if !MULTI_UI_TEST
        UserDefaults.standard.set(advancedDrawerExpanded, forKey: Self.prefAdvancedDrawerKey)
#endif
        applyAdvancedDrawerVisibility()
        updateControls()
    }

    private func applyAdvancedDrawerVisibility() {
        advancedDrawerSurface.isHidden = !advancedDrawerExpanded
        trafficEstimate.isHidden = !advancedDrawerExpanded
        advancedDrawerHeightConstraint?.constant = advancedDrawerExpanded ? 78 : 0
        advancedDrawerTopConstraint?.constant = advancedDrawerExpanded ? 8 : 0
        advancedToggleButton.glassStyle = advancedDrawerExpanded ? .clearPrimary : .clearSecondary
    }

    @objc private func speedPresetSelected(_ sender: NSButton) {
        guard !busy, let chosen = MultiSpeedPreset(rawValue: sender.tag) else { return }
        speedPreset = chosen
#if !MULTI_UI_TEST
        UserDefaults.standard.set(chosen.rawValue, forKey: Self.prefSpeedPresetKey)
#endif
        updateControls()
        let cands = activeScopeRows().filter { multiAutomaticNodeIsCandidate($0.nodeName) }.count
        status.stringValue = "已切换为「\(chosen.shortTitle)」优选预设（\(chosen.estimateSummary(candidateCount: max(1, cands)))）。"
    }

    @objc private func expandFullTablePressed(_ sender: Any?) {
        showFullNodeTable = true
#if !MULTI_UI_TEST
        UserDefaults.standard.set(true, forKey: Self.prefShowFullTableKey)
#endif
        updateControls()
    }

    @objc private func collapseFullTablePressed(_ sender: Any?) {
        showFullNodeTable = false
#if !MULTI_UI_TEST
        UserDefaults.standard.set(false, forKey: Self.prefShowFullTableKey)
#endif
        updateControls()
    }

    @objc private func recommendSwitchPressed(_ sender: NSButton) {
        guard !busy, !groupRefreshInFlight, !closed, !switchOutcomeUnknown,
              let targetID = recommendActionTargets[sender.tag],
              let batch = selectionPreview,
              let row = rows.first(where: { $0.identity == targetID }),
              let profile = batch.profiles.first(where: { $0.option.id == row.identity.profile }),
              profile.names.contains(where: { multiBytesEqual($0, row.nodeName) }) else { return }
        manualSwitchDisarmedSchedule = false
        beginManualSwitch(MultiPickerChoice(profile: profile, node: row.nodeName))
    }

    @objc private func recommendRetestPressed(_ sender: NSButton) {
        guard !busy, !groupRefreshInFlight, !closed,
              let targetID = recommendActionTargets[sender.tag],
              selectionPreview != nil,
              let sizeIndex = sizeValues.firstIndex(of: 20 * 1_048_576) else { return }
        disarm(); pendingWinner = nil; pendingManual = nil; funnelStage = 0; funnelPromotedSelection = nil
        pendingRetestRestore = (nodeSelection, parallelBox.stringValue, modePopup.indexOfSelectedItem, sizePopup.indexOfSelectedItem)
        isApplyingPresetOverride = true
        nodeSelection = [targetID]
        parallelBox.stringValue = "1"; modePopup.selectItem(at: 1); sizePopup.selectItem(at: sizeIndex)
        isApplyingPresetOverride = false
        currentRunSource = .retest
        reloadVisibleRows(preserving: targetID); updateControls()
        startManual(champRetestButton)
    }

    @objc private func recommendHistorySwitchPressed(_ sender: NSButton) {
        guard !busy, !groupRefreshInFlight, !closed, !switchOutcomeUnknown,
              let summary = recommendHistoryTargets[sender.tag] else { return }
        switchHistorySummary(summary)
    }

    @objc private func recommendTestTopProbedPressed(_ sender: Any?) {
        startFunnelTest(funnelButton)
    }

    private func rebuildRecommendCards() {
        guard viewMode == .live && !showFullNodeTable else { return }
        for v in recommendCardsStack.arrangedSubviews {
            recommendCardsStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        recommendActionTargets.removeAll()
        recommendHistoryTargets.removeAll()

        let scoped = activeScopeRows()
        let activeID = activeClashNodeIdentity()
        let verifiedTop = multiRank(scoped).filter { $0.eligibleScore != nil }.prefix(5)
        let probedTop = multiRank(scoped).filter {
            $0.eligibleScore == nil && $0.probeAlive == true && $0.probeLatencyMs != nil && multiAutomaticNodeIsCandidate($0.nodeName)
        }.prefix(5)

        func addFullWidth(_ view: NSView) {
            view.translatesAutoresizingMaskIntoConstraints = false
            recommendCardsStack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: recommendCardsStack.widthAnchor).isActive = true
        }

        if selected.isEmpty || selectionPreview == nil {
            let emptyCard = MultiClearFrostedSurface(style: .clearSecondary, cornerRadius: 12, isCapsule: false)
            let headline = label(selected.isEmpty ? "请先在上方勾选订阅源" : (previewFailureReason ?? "所选订阅节点读取失败"), size: 13.5, weight: .semibold)
            headline.alignment = .center
            headline.maximumNumberOfLines = 2
            let sub = label(selected.isEmpty ? "勾选后可自动合并重复节点，一键找到最快的路线" : "可取消勾选异常订阅或点击上方「刷新配置」重试", size: 11.5, color: MultiPalette.muted)
            sub.alignment = .center
            let cta = MultiClearGlassButton(title: selected.isEmpty ? "全选全部订阅" : "刷新配置", style: .clearPrimary, height: 30, hPadding: 16, fontSize: 12)
            cta.target = self
            cta.action = selected.isEmpty ? #selector(selectAllProfiles(_:)) : #selector(refresh(_:))
            cta.isEnabled = !busy && (!registry.isEmpty || !selected.isEmpty)
            let inner = NSStackView(views: [headline, sub, cta])
            inner.orientation = .vertical; inner.alignment = .centerX; inner.spacing = 8
            inner.translatesAutoresizingMaskIntoConstraints = false
            emptyCard.addSubview(inner)
            NSLayoutConstraint.activate([
                inner.centerXAnchor.constraint(equalTo: emptyCard.centerXAnchor),
                inner.topAnchor.constraint(equalTo: emptyCard.topAnchor, constant: 26),
                inner.bottomAnchor.constraint(equalTo: emptyCard.bottomAnchor, constant: -26),
                inner.leadingAnchor.constraint(greaterThanOrEqualTo: emptyCard.leadingAnchor, constant: 20),
                inner.trailingAnchor.constraint(lessThanOrEqualTo: emptyCard.trailingAnchor, constant: -20)
            ])
            addFullWidth(emptyCard)
            return
        }

        if !verifiedTop.isEmpty {
            let maxSpeed = max(12.0, verifiedTop.compactMap { $0.measurement?.downloadBytesPerSecond }.max().map { $0 / 1_048_576 } ?? 12.0)
            let activeSpeedMiB: Double? = activeID.flatMap { aid in
                rows.first(where: { $0.identity == aid })?.measurement.map { $0.downloadBytesPerSecond / 1_048_576 }
            }
            for (idx, item) in verifiedTop.enumerated() {
                guard let m = item.measurement else { continue }
                let card = MultiClearFrostedSurface(style: idx == 0 ? .clearPrimary : .clearSecondary, cornerRadius: 11, isCapsule: false)
                card.heightAnchor.constraint(equalToConstant: 62).isActive = true

                let rankLbl = label(idx == 0 ? "#1 最优" : "#\(idx + 1)", size: 11, weight: .bold,
                                    color: idx == 0 ? MultiPalette.accent : MultiPalette.muted, monospacedDigits: true)
                let rankPill = pillBadge(rankLbl, fill: idx == 0 ? MultiPalette.accent : MultiPalette.elevated,
                                         fillAlpha: idx == 0 ? 0.16 : 0.9, cornerRadius: 7, hPad: 8, vPad: 3)
                rankPill.widthAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true

                let isCur = (activeID == item.identity)
                let nameLbl = label(multiDisplayNodeName(item.nodeName), size: 13.5, weight: .semibold)
                nameLbl.lineBreakMode = .byTruncatingTail
                nameLbl.toolTip = item.nodeName
                nameLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

                var titleItems: [NSView] = [nameLbl]
                if isCur {
                    let curLbl = label("使用中", size: 9.5, weight: .bold, color: MultiPalette.success)
                    titleItems.append(pillBadge(curLbl, fill: MultiPalette.successSurface, fillAlpha: 1.0, cornerRadius: 5, hPad: 6, vPad: 1.5))
                }
                if dedupEnabled && item.duplicateCount > 1 {
                    let dupLbl = label("×\(item.duplicateCount) 订阅", size: 9.5, weight: .semibold, color: MultiPalette.accent)
                    let dupPill = pillBadge(dupLbl, fill: MultiPalette.accent, fillAlpha: 0.14, cornerRadius: 5, hPad: 5, vPad: 1.5)
                    dupPill.toolTip = "同入口共 \(item.duplicateCount) 个节点：\(item.duplicateSources.joined(separator: " / "))"
                    titleItems.append(dupPill)
                }
                let titleRow = row(titleItems, spacing: 6)

                let shortSub = compactProfileName(forProfileID: item.identity.profile, fallbackName: item.profileName)
                let proto = (item.effectiveNodeType ?? "").uppercased()
                let ageText = multiRelativeAgeText(item.testedAt).map { " · \($0)" } ?? ""
                let speedMiB = m.downloadBytesPerSecond / 1_048_576
                let deltaText: String
                if !isCur, let curSpd = activeSpeedMiB, speedMiB - curSpd >= 0.5 {
                    deltaText = String(format: " · 比当前快 +%.1f MiB/s", speedMiB - curSpd)
                } else {
                    deltaText = ""
                }
                let subLbl = label("\(shortSub)\(proto.isEmpty ? "" : " · \(proto)")\(ageText)\(deltaText)", size: 11, color: MultiPalette.muted)
                subLbl.lineBreakMode = .byTruncatingTail
                let leftCol = NSStackView(views: [titleRow, subLbl])
                leftCol.orientation = .vertical; leftCol.alignment = .leading; leftCol.spacing = 2
                leftCol.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

                let speedBar = MultiSpeedBarCellView()
                speedBar.translatesAutoresizingMaskIntoConstraints = false
                speedBar.widthAnchor.constraint(equalToConstant: 112).isActive = true
                speedBar.heightAnchor.constraint(equalToConstant: 30).isActive = true
                speedBar.configure(text: String(format: "%.2f MiB/s", speedMiB),
                                   fraction: CGFloat(min(1.0, speedMiB / maxSpeed)),
                                   isTesting: false, isTopRoute: idx == 0)

                let latColor: NSColor = m.latencyMilliseconds <= 80 ? MultiPalette.success : (m.latencyMilliseconds >= 260 ? MultiPalette.warning : MultiPalette.text)
                let latLbl = label(String(format: "%.0f ms", m.latencyMilliseconds), size: 12, weight: .semibold, color: latColor, monospacedDigits: true)
                latLbl.widthAnchor.constraint(equalToConstant: 56).isActive = true
                latLbl.alignment = .right

                let failPct = m.headAttempts > 0 ? 100.0 * Double(m.headAttempts - m.headSuccesses) / Double(m.headAttempts) : 0
                let failLbl = label(String(format: "失败 %.0f%%", failPct), size: 11,
                                    color: failPct > 0 ? MultiPalette.warning : MultiPalette.muted, monospacedDigits: true)
                failLbl.widthAnchor.constraint(equalToConstant: 58).isActive = true
                failLbl.alignment = .right

                let scoreText = item.eligibleScore.map { String(format: "%.1f", $0) } ?? "—"
                let scoreLbl = label(idx == 0 ? "★ \(scoreText)" : scoreText, size: 12, weight: .bold,
                                     color: idx == 0 ? MultiPalette.accent : MultiPalette.text, monospacedDigits: true)
                scoreLbl.widthAnchor.constraint(equalToConstant: 48).isActive = true
                scoreLbl.alignment = .right

                let tag = 500 + idx
                recommendActionTargets[tag] = item.identity

                let switchBtn = MultiClearGlassButton(
                    title: isCur ? "使用中" : "切换",
                    symbol: isCur ? "checkmark" : "bolt.fill",
                    style: isCur ? .clearSubtle : (idx == 0 ? .darkEmeraldPill : .clearSecondary),
                    height: 28, hPadding: 11, fontSize: 11.5
                )
                switchBtn.tag = tag
                switchBtn.target = self
                switchBtn.action = #selector(recommendSwitchPressed(_:))
                switchBtn.isEnabled = !isCur && !busy && !groupRefreshInFlight && !switchOutcomeUnknown && selectionPreview != nil

                let retestBtn = MultiClearGlassButton(title: "复测", style: .clearSubtle, height: 28, hPadding: 8, fontSize: 11)
                retestBtn.tag = tag
                retestBtn.target = self
                retestBtn.action = #selector(recommendRetestPressed(_:))
                retestBtn.isEnabled = !busy && !groupRefreshInFlight && selectionPreview != nil

                let contentRow = row([rankPill, leftCol, spacer(), speedBar, latLbl, failLbl, scoreLbl, retestBtn, switchBtn], spacing: 10)
                contentRow.translatesAutoresizingMaskIntoConstraints = false
                card.addSubview(contentRow)
                NSLayoutConstraint.activate([
                    contentRow.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
                    contentRow.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
                    contentRow.centerYAnchor.constraint(equalTo: card.centerYAnchor)
                ])
                addFullWidth(card)
            }
            return
        }

        if !probedTop.isEmpty {
            let notice = MultiClearFrostedSurface(style: .warningBanner, cornerRadius: 10, isCapsule: false)
            let noticeLbl = label("以下仅按 0 流量探活延迟排序，尚未测下载速度（低延迟节点也可能限速或无法下载）", size: 11.5, weight: .medium, color: MultiPalette.warning)
            let goBtn = MultiClearGlassButton(title: "立即稳态测速前 \(min(speedPreset.stage1Limit, probedTop.count)) 名", symbol: "sparkles", style: .clearPrimary, height: 24, hPadding: 10, fontSize: 11)
            goBtn.target = self; goBtn.action = #selector(recommendTestTopProbedPressed(_:))
            goBtn.isEnabled = !busy && !groupRefreshInFlight
            let nr = row([symbolIcon("info.circle.fill", color: MultiPalette.warning, size: 12), noticeLbl, spacer(), goBtn], spacing: 8)
            nr.translatesAutoresizingMaskIntoConstraints = false
            notice.addSubview(nr)
            NSLayoutConstraint.activate([
                nr.leadingAnchor.constraint(equalTo: notice.leadingAnchor, constant: 12),
                nr.trailingAnchor.constraint(equalTo: notice.trailingAnchor, constant: -10),
                nr.topAnchor.constraint(equalTo: notice.topAnchor, constant: 6),
                nr.bottomAnchor.constraint(equalTo: notice.bottomAnchor, constant: -6)
            ])
            addFullWidth(notice)

            for (idx, item) in probedTop.enumerated() {
                let card = MultiClearFrostedSurface(style: .clearSecondary, cornerRadius: 11, isCapsule: false)
                card.heightAnchor.constraint(equalToConstant: 54).isActive = true
                let rankLbl = label("#\(idx + 1)", size: 11, weight: .bold, color: MultiPalette.muted, monospacedDigits: true)
                rankLbl.widthAnchor.constraint(equalToConstant: 26).isActive = true
                let isCur = (activeID == item.identity)
                let nameLbl = label(multiDisplayNodeName(item.nodeName), size: 13, weight: .semibold)
                nameLbl.lineBreakMode = .byTruncatingTail
                let shortSub = compactProfileName(forProfileID: item.identity.profile, fallbackName: item.profileName)
                let dupSuffix = (dedupEnabled && item.duplicateCount > 1) ? " · ×\(item.duplicateCount) 订阅" : ""
                let subLbl = label("\(shortSub)\(dupSuffix) · 仅探活（未测下载）", size: 11, color: MultiPalette.muted)
                let leftCol = NSStackView(views: [nameLbl, subLbl])
                leftCol.orientation = .vertical; leftCol.alignment = .leading; leftCol.spacing = 2
                leftCol.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

                let lat = item.probeLatencyMs ?? 0
                let latLbl = label(String(format: "%.0f ms", lat), size: 13, weight: .semibold,
                                   color: lat <= 100 ? MultiPalette.success : MultiPalette.text, monospacedDigits: true)
                let jitLbl = label(String(format: "抖动 %.1f ms", item.probeJitterMs ?? 0), size: 11, color: MultiPalette.muted, monospacedDigits: true)

                let tag = 600 + idx
                recommendActionTargets[tag] = item.identity
                let testBtn = MultiClearGlassButton(title: "测速验证", symbol: "speedometer", style: .clearPrimary, height: 26, hPadding: 10, fontSize: 11)
                testBtn.tag = tag; testBtn.target = self; testBtn.action = #selector(recommendRetestPressed(_:))
                testBtn.isEnabled = !busy && !groupRefreshInFlight
                let switchBtn = MultiClearGlassButton(title: isCur ? "使用中" : "试切", style: .clearSubtle, height: 26, hPadding: 9, fontSize: 11)
                switchBtn.tag = tag; switchBtn.target = self; switchBtn.action = #selector(recommendSwitchPressed(_:))
                switchBtn.isEnabled = !isCur && !busy && !groupRefreshInFlight && !switchOutcomeUnknown

                let cr = row([rankLbl, leftCol, spacer(), latLbl, jitLbl, testBtn, switchBtn], spacing: 10)
                cr.translatesAutoresizingMaskIntoConstraints = false
                card.addSubview(cr)
                NSLayoutConstraint.activate([
                    cr.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
                    cr.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
                    cr.centerYAnchor.constraint(equalTo: card.centerYAnchor)
                ])
                addFullWidth(card)
            }
            return
        }

        // Fallback 3: Show proven 7-day historical mainstays matching current selected subscriptions (0 traffic!)
        let historical = historySummaries.filter { s in
            selected.contains(s.identity.profile) && s.successCount > 0 && canResolveRegistryOption(for: s)
        }.prefix(5)
        if !historical.isEmpty {
            let banner = MultiClearFrostedSurface(style: .clearSubtle, cornerRadius: 10, isCapsule: false)
            let bLbl = label("尚未进行本次测速 · 以下为近 7 天实测稳健主力（0 流量），点右上角「帮我找更快的」测最新网速", size: 11.5, color: MultiPalette.muted)
            let br = row([symbolIcon("clock.arrow.circlepath", color: MultiPalette.accent, size: 12), bLbl, spacer()], spacing: 7)
            br.translatesAutoresizingMaskIntoConstraints = false
            banner.addSubview(br)
            NSLayoutConstraint.activate([
                br.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: 12),
                br.trailingAnchor.constraint(equalTo: banner.trailingAnchor, constant: -12),
                br.topAnchor.constraint(equalTo: banner.topAnchor, constant: 7),
                br.bottomAnchor.constraint(equalTo: banner.bottomAnchor, constant: -7)
            ])
            addFullWidth(banner)

            for (idx, s) in historical.enumerated() {
                let card = MultiClearFrostedSurface(style: .clearSecondary, cornerRadius: 11, isCapsule: false)
                card.heightAnchor.constraint(equalToConstant: 56).isActive = true
                let isCur = (activeID == MultiIdentity(profile: s.identity.profile, node: s.nodeName))
                let rankLbl = label("#\(idx + 1)", size: 11, weight: .bold, color: idx == 0 ? MultiPalette.accent : MultiPalette.muted, monospacedDigits: true)
                rankLbl.widthAnchor.constraint(equalToConstant: 26).isActive = true
                let nameLbl = label(multiDisplayNodeName(s.nodeName), size: 13, weight: .semibold)
                nameLbl.lineBreakMode = .byTruncatingTail
                let shortSub = compactProfileName(forProfileID: s.identity.profile, fallbackName: s.profileName, fallbackUID: s.profileUID)
                let subLbl = label("\(shortSub) · 历史主力 · 样本 \(s.successCount)/\(s.totalCount) · 可用率 \(Int(round(s.availabilityRate * 100)))%", size: 11, color: MultiPalette.muted)
                let leftCol = NSStackView(views: [nameLbl, subLbl])
                leftCol.orientation = .vertical; leftCol.alignment = .leading; leftCol.spacing = 2
                leftCol.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

                let spdLbl = label(String(format: "%.2f MiB/s", s.weightedMedianSpeedBytesPerSecond / 1_048_576), size: 12.5, weight: .semibold, color: MultiPalette.text, monospacedDigits: true)
                let latLbl = label(String(format: "%.0f ms", s.weightedMedianLatencyMs), size: 11.5, color: MultiPalette.muted, monospacedDigits: true)
                let scoreLbl = label(String(format: "长效 %.1f", s.longTermScore), size: 11.5, weight: .semibold, color: MultiPalette.accent, monospacedDigits: true)

                let tag = 700 + idx
                recommendHistoryTargets[tag] = s
                let swBtn = MultiClearGlassButton(title: isCur ? "使用中" : "切换", symbol: isCur ? "checkmark" : "bolt.fill",
                                                  style: isCur ? .clearSubtle : .clearSecondary, height: 26, hPadding: 10, fontSize: 11)
                swBtn.tag = tag; swBtn.target = self; swBtn.action = #selector(recommendHistorySwitchPressed(_:))
                swBtn.isEnabled = !isCur && !busy && !groupRefreshInFlight && !switchOutcomeUnknown

                let cr = row([rankLbl, leftCol, spacer(), spdLbl, latLbl, scoreLbl, swBtn], spacing: 10)
                cr.translatesAutoresizingMaskIntoConstraints = false
                card.addSubview(cr)
                NSLayoutConstraint.activate([
                    cr.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
                    cr.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
                    cr.centerYAnchor.constraint(equalTo: card.centerYAnchor)
                ])
                addFullWidth(card)
            }
            return
        }

        // Fallback 4: Clean welcoming first-run card
        let cands = scoped.filter { multiAutomaticNodeIsCandidate($0.nodeName) }.count
        let welcome = MultiClearFrostedSurface(style: .clearSecondary, cornerRadius: 12, isCapsule: false)
        let dedupNote = (dedupEnabled && currentDedup.hiddenDuplicateCount > 0)
            ? "已自动合并 \(currentDedup.hiddenDuplicateCount) 个跨订阅重复节点，保留 \(scoped.count) 个独立节点"
            : "已载入 \(scoped.count) 个节点"
        let title = label("一键找出当前最快节点", size: 15, weight: .bold)
        let desc = label("\(dedupNote) · 0流量秒扫排清死节点 → 前 \(min(max(1, cands), speedPreset.stage1Limit)) 名 \(speedPreset.steadySeconds) 秒稳态测速（\(speedPreset.estimateSummary(candidateCount: max(1, cands)))）", size: 12, color: MultiPalette.muted)
        desc.alignment = .center
        desc.maximumNumberOfLines = 2
        let startCTA = MultiClearGlassButton(title: "帮我找更快的", symbol: "sparkles", style: .clearPrimary, height: 34, hPadding: 20, fontSize: 13)
        startCTA.isProminent = true
        startCTA.target = self; startCTA.action = #selector(startFunnelTest(_:))
        startCTA.isEnabled = !busy && !groupRefreshInFlight && !scoped.isEmpty
        let inner = NSStackView(views: [title, desc, startCTA])
        inner.orientation = .vertical; inner.alignment = .centerX; inner.spacing = 10
        inner.translatesAutoresizingMaskIntoConstraints = false
        welcome.addSubview(inner)
        NSLayoutConstraint.activate([
            inner.centerXAnchor.constraint(equalTo: welcome.centerXAnchor),
            inner.topAnchor.constraint(equalTo: welcome.topAnchor, constant: 34),
            inner.bottomAnchor.constraint(equalTo: welcome.bottomAnchor, constant: -34),
            inner.leadingAnchor.constraint(greaterThanOrEqualTo: welcome.leadingAnchor, constant: 24),
            inner.trailingAnchor.constraint(lessThanOrEqualTo: welcome.trailingAnchor, constant: -24)
        ])
        addFullWidth(welcome)
    }
    @objc private func refreshShortcut(_ sender: Any?) {
        guard !busy, !groupRefreshInFlight else { return }
        refresh(nil)
    }
    @objc private func switchToLiveShortcut(_ sender: Any?) {
        setViewMode(.live, announce: true)
    }
    @objc private func switchToHistoryShortcut(_ sender: Any?) {
        setViewMode(.history, announce: true)
    }
    @objc private func manualHealthProbePressed(_ sender: Any?) {
        guard !closed, !busy, !groupRefreshInFlight else { return }
        guard selectedGroupCapture() != nil else {
            status.stringValue = "请先选择当前订阅策略组，再探测活跃节点延迟。"
            return
        }
        guard !healthProbeInFlight else { return }
        healthProbeStatusText = "● 探测中…"
        healthProbeStatusColor = MultiPalette.accent
        updatePatrolStatusText()
        tickPassiveHealthProbe()
    }
    private func activeClashNodeIdentity() -> MultiIdentity? {
        guard let capture = selectedGroupCapture() else { return nil }
        return MultiIdentity(profile: capture.profile.option.id, node: capture.now)
    }
    private func refreshActiveNodeVisuals() {
        let count = resultTable.numberOfRows
        guard count > 0 else { return }
        let activeID = activeClashNodeIdentity()
        for r in 0..<count {
            if let rv = resultTable.rowView(atRow: r, makeIfNecessary: false) as? MultiResultRowView {
                if viewMode == .history, historyVisibleIndices.indices.contains(r) {
                    let s = historySummaries[historyVisibleIndices[r]]
                    rv.isCurrentActiveNode = (activeID == MultiIdentity(profile: s.identity.profile, node: s.nodeName))
                } else if viewMode == .live, visibleRows.indices.contains(r), rows.indices.contains(visibleRows[r]) {
                    rv.isCurrentActiveNode = (activeID == rows[visibleRows[r]].identity)
                } else {
                    rv.isCurrentActiveNode = false
                }
            }
        }
        let nodeCol = resultTable.column(withIdentifier: NSUserInterfaceItemIdentifier("node"))
        if nodeCol >= 0 {
            resultTable.reloadData(forRowIndexes: IndexSet(integersIn: 0..<count), columnIndexes: IndexSet(integer: nodeCol))
        }
    }
    private func toggleSelectedRowWithSpace() -> Bool {
        guard !busy else { return false }
        if viewMode == .history {
            let selectedRows = resultTable.selectedRowIndexes.filter { historyVisibleIndices.indices.contains($0) }
            guard !selectedRows.isEmpty else { return false }
            let ids = selectedRows.map { historySummaries[historyVisibleIndices[$0]].identity }
            let shouldCheck = ids.contains { !historySelection.contains($0) }
            changeHistorySelection(ids, checked: shouldCheck)
            return true
        }
        guard viewMode == .live, nodeSelection != nil else { return false }
        let selectedRow = resultTable.selectedRow
        guard visibleRows.indices.contains(selectedRow), rows.indices.contains(visibleRows[selectedRow]) else { return false }
        let identity = rows[visibleRows[selectedRow]].identity
        let currentlyChecked = nodeSelection?.contains(identity) == true
        changeNodeSelection([identity], checked: !currentlyChecked)
        return true
    }
    private func copySelectedRowWithShortcut() -> Bool {
        if viewMode == .history {
            let targets = selectedHistoryTargets(preferredRow: resultTable.selectedRow >= 0 ? resultTable.selectedRow : nil)
            guard !targets.isEmpty else { return false }
            let text = targets.map(\.nodeName).joined(separator: "\n")
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            status.stringValue = targets.count == 1 ? "已复制节点名称：\(targets[0].nodeName)" : "已复制 \(targets.count) 个长效节点名称。"
            return true
        } else {
            let selectedRow = resultTable.selectedRow
            guard selectedRow >= 0, visibleRows.indices.contains(selectedRow), rows.indices.contains(visibleRows[selectedRow]) else { return false }
            let name = rows[visibleRows[selectedRow]].nodeName
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(name, forType: .string)
            status.stringValue = "已复制节点名称：\(name)"
            return true
        }
    }
    func selectedHistoryTargets(preferredRow: Int? = nil) -> [TelemetryNodeSummary] {
        let visibleChecked = historyVisibleIndices.compactMap { idx -> TelemetryNodeSummary? in
            let s = historySummaries[idx]
            return historySelection.contains(s.identity) ? s : nil
        }
        if !visibleChecked.isEmpty { return visibleChecked }
        let allChecked = historySummaries.filter { historySelection.contains($0.identity) }
        if !allChecked.isEmpty { return allChecked }
        let highlighted = resultTable.selectedRowIndexes.filter { historyVisibleIndices.indices.contains($0) }
        if highlighted.count > 1, (preferredRow == nil || highlighted.contains(preferredRow!)) {
            return highlighted.sorted().map { historySummaries[historyVisibleIndices[$0]] }
        }
        if let r = preferredRow, historyVisibleIndices.indices.contains(r) {
            return [historySummaries[historyVisibleIndices[r]]]
        }
        if resultTable.selectedRow >= 0, historyVisibleIndices.indices.contains(resultTable.selectedRow) {
            return [historySummaries[historyVisibleIndices[resultTable.selectedRow]]]
        }
        return []
    }
    private func changeHistorySelection(_ identities: [TelemetryIdentity], checked: Bool) {
        guard !busy else { return }
        if checked {
            for id in identities { historySelection.insert(id) }
        } else {
            for id in identities { historySelection.remove(id) }
        }
        let checkCol = resultTable.column(withIdentifier: NSUserInterfaceItemIdentifier("check"))
        if viewMode == .history && checkCol >= 0 && resultTable.numberOfRows > 0 {
            resultTable.reloadData(forRowIndexes: IndexSet(integersIn: 0..<resultTable.numberOfRows), columnIndexes: IndexSet(integer: checkCol))
        }
        updateControls()
        let visCheckedCount = historyVisibleIndices.filter { historySelection.contains(historySummaries[$0].identity) }.count
        status.stringValue = visCheckedCount > 0
            ? "长效优选榜已勾选 \(visCheckedCount) / \(historyVisibleIndices.count) 个节点；可直接点击上方开始测速、加压复测或右键批量操作。"
            : "已取消勾选长效候选节点。"
    }
    @objc private func toggleHistoryNode(_ sender: MultiNodeCheckbox) {
        guard !busy, let id = sender.telemetryIdentity else { return }
        changeHistorySelection([id], checked: sender.state == .on)
    }
    @objc private func historySelectAllVisible(_ sender: Any?) {
        guard !busy, !historyVisibleIndices.isEmpty else { return }
        let ids = historyVisibleIndices.map { historySummaries[$0].identity }
        changeHistorySelection(ids, checked: true)
    }
    @objc private func historyClearSelection(_ sender: Any?) {
        guard !busy, !historySelection.isEmpty else { return }
        historySelection.removeAll()
        if viewMode == .history && resultTable.numberOfRows > 0 {
            let checkCol = resultTable.column(withIdentifier: NSUserInterfaceItemIdentifier("check"))
            if checkCol >= 0 {
                resultTable.reloadData(forRowIndexes: IndexSet(integersIn: 0..<resultTable.numberOfRows), columnIndexes: IndexSet(integer: checkCol))
            }
        }
        updateControls()
        status.stringValue = "已清空长效优选榜勾选。"
    }
    private func updateRowContextMenu() {
        let targetRow = resultTable.clickedRow >= 0 ? resultTable.clickedRow : resultTable.selectedRow
        let isHist = (viewMode == .history)
        let hasRow = targetRow >= 0 && (isHist ? historyVisibleIndices.indices.contains(targetRow) : visibleRows.indices.contains(targetRow))
        let ready = !busy && !groupRefreshInFlight && !closed
        rowMenuCheckOnlyItem.isHidden = false
        rowMenuProbeItem.isHidden = isHist
        rowMenuFilterProfileItem.isHidden = isHist
        rowMenuJumpLiveItem.isHidden = !isHist
        guard hasRow else {
            rowMenuFilterRegionItem.isHidden = true
            for item in [rowMenuSwitchItem, rowMenuProbeItem, rowMenuRetestItem, rowMenuCheckOnlyItem, rowMenuFilterProfileItem,
                         rowMenuFilterRegionItem, rowMenuJumpLiveItem, rowMenuCopyNameItem, rowMenuCopySummaryItem] {
                item.isEnabled = false
            }
            return
        }
        if isHist {
            let s = historySummaries[historyVisibleIndices[targetRow]]
            let histScope = historySelectedOnly ? historySummaries.filter { selected.contains($0.identity.profile) } : historySummaries
            let distinctHistRegions = Set(histScope.map { telemetryClassifyNodeRegion($0.nodeName) }.filter { $0 != .other })
            let region = telemetryClassifyNodeRegion(s.nodeName)
            let canFilterReg = distinctHistRegions.count >= 2 && region != .other
            rowMenuFilterRegionItem.isHidden = !canFilterReg
            rowMenuFilterRegionItem.title = "仅筛选「\(region.chipTitle)」地区"
            rowMenuFilterRegionItem.isEnabled = !busy && canFilterReg
            let targets = selectedHistoryTargets(preferredRow: targetRow)
            let batchCount = targets.count
            let resolvableTargets = targets.filter { canResolveRegistryOption(for: $0) }
            let canResolve = canResolveRegistryOption(for: s)
            rowMenuSwitchItem.isEnabled = ready && !switchOutcomeUnknown && canResolve
            rowMenuRetestItem.title = batchCount > 1 ? "批量 20MiB 加压复测已选 (\(batchCount) 个)" : "单独 20MiB 加压复测此节点"
            rowMenuRetestItem.isEnabled = ready && !resolvableTargets.isEmpty
            rowMenuCheckOnlyItem.title = "仅勾选此节点"
            rowMenuCheckOnlyItem.isEnabled = !busy
            rowMenuJumpLiveItem.title = batchCount > 1 ? "将已选 \(batchCount) 个同步到实时队列" : "在实时队列中查看"
            rowMenuJumpLiveItem.isEnabled = !busy && !resolvableTargets.isEmpty
            rowMenuCopyNameItem.title = batchCount > 1 ? "复制已选节点名称 (\(batchCount) 个)" : "复制节点名称"
            rowMenuCopySummaryItem.title = batchCount > 1 ? "复制已选测速摘要 (\(batchCount) 个)" : "复制测速摘要"
            rowMenuCopyNameItem.isEnabled = true
            rowMenuCopySummaryItem.isEnabled = true
        } else {
            let row = rows[visibleRows[targetRow]]
            let distinctLiveRegions = Set(rows.map(\.region).filter { $0 != .other })
            let canFilterReg = distinctLiveRegions.count >= 2 && row.region != .other
            rowMenuRetestItem.title = "单独 20MiB 加压复测此节点"
            rowMenuCheckOnlyItem.title = "仅勾选此节点"
            rowMenuCopyNameItem.title = "复制节点名称"
            rowMenuCopySummaryItem.title = "复制测速摘要"
            rowMenuSwitchItem.isEnabled = ready && !switchOutcomeUnknown && selectionPreview != nil
            rowMenuProbeItem.isEnabled = ready && selectionPreview != nil
            rowMenuRetestItem.isEnabled = ready && selectionPreview != nil
            rowMenuCheckOnlyItem.isEnabled = !busy && nodeSelection != nil
            rowMenuFilterProfileItem.isEnabled = !busy && selectionPreview != nil
            let compactSub = compactProfileName(forProfileID: row.identity.profile, fallbackName: row.profileName)
            let shortProfile = compactSub.count > 18 ? String(compactSub.prefix(18)) + "…" : compactSub
            rowMenuFilterProfileItem.title = "仅筛选「\(shortProfile)」"
            rowMenuFilterRegionItem.isHidden = !canFilterReg
            rowMenuFilterRegionItem.title = "仅筛选「\(row.region.chipTitle)」地区"
            rowMenuFilterRegionItem.isEnabled = !busy && canFilterReg
            rowMenuCopyNameItem.isEnabled = true
            rowMenuCopySummaryItem.isEnabled = true
        }
    }
    @objc private func emptyStatePrimaryPressed(_ sender: Any?) {
        switch emptyStateActionMode {
        case 1:
            guard !busy, let current = registry.first(where: { $0.isCurrent }) else { return }
            selected = [current.id]
            pendingWinner = nil; pendingManual = nil; manualSwitchDisarmedSchedule = false; nodeSelection = nil; selectionPreview = nil; previewFailureReason = nil
            rows = []; visibleRows = []; resultTable.deselectAll(nil); resultTable.reloadData(); invalidateGroups()
            disarm("订阅选择已变化，定时已停止。"); disarmPatrol("订阅选择已变化，智能巡检已停止。")
            updateControls(); loadNodePreview()
        case 2:
            selectAllProfiles(sender)
        case 3:
            refresh(sender)
        case 4:
            if viewMode == .history {
                historySearch.stringValue = ""
                historySelectedOnly = false
                historyRegionFilter = nil
                reloadVisibleHistoryRows()
                updateControls()
            } else {
                nodeSearch.stringValue = ""
                statusFilter = .all
                activeRegionFilter = nil
                reloadVisibleRows()
                updateControls()
            }
        case 5:
            setViewMode(.live, announce: true)
        default:
            break
        }
    }
    @objc private func selectAllProfiles(_ sender: Any?) {
        guard !busy, !registry.isEmpty else { return }
        let all = Set(registry.map(\.id))
        guard selected != all else { return }
        selected = all
        pendingWinner = nil; pendingManual = nil; manualSwitchDisarmedSchedule = false; nodeSelection = nil; selectionPreview = nil; previewFailureReason = nil
        rows = []; visibleRows = []; resultTable.deselectAll(nil); resultTable.reloadData(); invalidateGroups()
        disarm("订阅选择已变化，定时已停止。"); disarmPatrol("订阅选择已变化，智能巡检已停止。")
        updateControls(); if !selected.isEmpty { loadNodePreview() }
    }
    @objc private func clearAllProfiles(_ sender: Any?) {
        guard !busy, !selected.isEmpty else { return }
        selected.removeAll()
        pendingWinner = nil; pendingManual = nil; manualSwitchDisarmedSchedule = false; nodeSelection = nil; selectionPreview = nil; previewFailureReason = nil
        rows = []; visibleRows = []; resultTable.deselectAll(nil); resultTable.reloadData(); invalidateGroups()
        disarm("订阅选择已变化，定时已停止。"); disarmPatrol("订阅选择已变化，智能巡检已停止。")
        status.stringValue = "已清空订阅选择。"
        updateControls()
    }
    @objc private func toggleProfile(_ sender: NSButton) {
        guard !busy, registry.indices.contains(sender.tag) else { return }
        let id = registry[sender.tag].id
        if sender.state == .on { selected.insert(id) } else { selected.remove(id) }
        pendingWinner = nil; pendingManual = nil; manualSwitchDisarmedSchedule = false; nodeSelection = nil; selectionPreview = nil; previewFailureReason = nil
        rows = []; visibleRows = []; resultTable.deselectAll(nil); resultTable.reloadData(); invalidateGroups()
        disarm("订阅选择已变化，定时已停止。"); disarmPatrol("订阅选择已变化，智能巡检已停止。")
        updateControls(); if !selected.isEmpty { loadNodePreview() }
    }
    private func applyProfileSelectionSet(_ newSelected: Set<Data>, statusMessage: String? = nil) {
        selected = newSelected
        pendingWinner = nil; pendingManual = nil; manualSwitchDisarmedSchedule = false; nodeSelection = nil; selectionPreview = nil; previewFailureReason = nil
        rows = []; visibleRows = []; resultTable.deselectAll(nil); resultTable.reloadData(); invalidateGroups()
        disarm("订阅选择已变化，定时已停止。"); disarmPatrol("订阅选择已变化，智能巡检已停止。")
        if let msg = statusMessage { status.stringValue = msg }
        updateControls(); if !selected.isEmpty { loadNodePreview() }
    }
    private func soloOrRestoreProfile(at index: Int) {
        guard !busy, registry.indices.contains(index) else { return }
        let option = registry[index]
        if selected == [option.id] && registry.count > 1 {
            applyProfileSelectionSet(Set(registry.map(\.id)), statusMessage: "已恢复全选全部 \(registry.count) 个订阅。")
        } else {
            let shortSub = compactProfileName(forProfileID: option.id, fallbackName: option.name)
            applyProfileSelectionSet([option.id], statusMessage: "已独选订阅：\(shortSub)（再次 ⌥ 点击恢复全选）。")
        }
    }
    @objc private func soloProfileMenuAction(_ sender: NSMenuItem) {
        soloOrRestoreProfile(at: sender.tag)
    }
    @objc private func copyProfileUIDMenuAction(_ sender: NSMenuItem) {
        guard registry.indices.contains(sender.tag) else { return }
        let opt = registry[sender.tag]
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(opt.uid, forType: .string)
        status.stringValue = "已复制订阅 UID：\(opt.uid)"
    }
    private func makeProfilePillMenu(index: Int) -> NSMenu {
        let menu = NSMenu(title: "订阅操作")
        menu.autoenablesItems = false
        let soloItem = NSMenuItem(title: "独选此订阅（⌥ 点击）", action: #selector(soloProfileMenuAction(_:)), keyEquivalent: "")
        soloItem.target = self; soloItem.tag = index; soloItem.isEnabled = !busy
        let allItem = NSMenuItem(title: "勾选全部订阅", action: #selector(selectAllProfiles(_:)), keyEquivalent: "")
        allItem.target = self; allItem.isEnabled = !busy && selected.count < registry.count
        let copyItem = NSMenuItem(title: "复制订阅 UID", action: #selector(copyProfileUIDMenuAction(_:)), keyEquivalent: "")
        copyItem.target = self; copyItem.tag = index
        menu.addItem(soloItem); menu.addItem(allItem); menu.addItem(NSMenuItem.separator()); menu.addItem(copyItem)
        return menu
    }
    @objc private func toggleProfilePill(_ sender: NSButton) {
        guard !busy, registry.indices.contains(sender.tag) else { return }
        if NSEvent.modifierFlags.contains(.option) {
            soloOrRestoreProfile(at: sender.tag)
            return
        }
        let id = registry[sender.tag].id
        var next = selected
        if next.contains(id) { next.remove(id) } else { next.insert(id) }
        applyProfileSelectionSet(next)
    }
    private func rebuildSubscriptionPills() {
        if registry.isEmpty {
            if renderedPillKeys.isEmpty && subPillsStack.arrangedSubviews.count == 1 && !(subPillsStack.arrangedSubviews[0] is MultiClearGlassButton) {
                return
            }
            for view in subPillsStack.arrangedSubviews {
                subPillsStack.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
            renderedPillKeys = []
            let emptyLbl = label("未检测到订阅源", size: 11.5, weight: .medium, color: MultiPalette.muted)
            subPillsStack.addArrangedSubview(emptyLbl)
            return
        }
        let targetOptions = registry
        var nameCounts: [String: Int] = [:]
        for opt in targetOptions { nameCounts[opt.name, default: 0] += 1 }
        let loadedCounts: [Data: Int] = Dictionary(uniqueKeysWithValues: (selectionPreview?.profiles ?? []).map { ($0.option.id, $0.names.count) })
        func pillDisplayTitle(_ option: ProfileOption, checked: Bool) -> String {
            let base = multiFriendlyProfileName(option.name)
            let dupTag = (nameCounts[option.name] ?? 0) > 1 ? " · \(String(option.uid.prefix(4)))" : ""
            let suffix = option.isCurrent ? " · 当前" : ""
            let prefix = checked ? "✓ " : ""
            return "\(prefix)\(base)\(dupTag)\(suffix)"
        }
        func pillTooltip(_ option: ProfileOption) -> String {
            let suffix = option.isCurrent ? "（当前订阅）" : ""
            let countNote = loadedCounts[option.id].map { " · \($0) 节点" } ?? ""
            let soloHint = targetOptions.count > 1 ? "\n点击勾选/取消 · ⌥点击独选此订阅 · 右键更多操作" : ""
            return "\(option.name) [\(option.uid)]\(countNote)\(suffix)\(soloHint)"
        }
        let targetKeys = targetOptions.map { ($0.id, $0.name, $0.isCurrent) }
        let canReuse = targetKeys.count == renderedPillKeys.count &&
            subPillsStack.arrangedSubviews.count == targetKeys.count &&
            zip(targetKeys, renderedPillKeys).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 && $0.2 == $1.2 } &&
            subPillsStack.arrangedSubviews.allSatisfy { $0 is MultiClearGlassButton }
        if canReuse {
            for (idx, option) in targetOptions.enumerated() {
                guard let pill = subPillsStack.arrangedSubviews[idx] as? MultiClearGlassButton else { continue }
                let isChecked = selected.contains(option.id)
                let title = pillDisplayTitle(option, checked: isChecked)
                let style: MultiClearGlassStyle = isChecked ? .clearPrimary : .clearSecondary
                let dotColor = option.isCurrent ? MultiPalette.success : (isChecked ? MultiPalette.accent : MultiPalette.faint)
                let enabled = !busy
                if pill.title != title { pill.title = title }
                if pill.glassStyle != style { pill.glassStyle = style }
                if pill.leadingDotColor != dotColor { pill.leadingDotColor = dotColor }
                if pill.isEnabled != enabled { pill.isEnabled = enabled }
                if pill.tag != idx { pill.tag = idx }
                pill.toolTip = pillTooltip(option)
                pill.menu = makeProfilePillMenu(index: idx)
            }
            return
        }
        for view in subPillsStack.arrangedSubviews {
            subPillsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        renderedPillKeys = targetKeys
        for (idx, option) in targetOptions.enumerated() {
            let isChecked = selected.contains(option.id)
            let pill = MultiClearGlassButton(
                title: pillDisplayTitle(option, checked: isChecked),
                style: isChecked ? .clearPrimary : .clearSecondary,
                height: 28,
                hPadding: 12,
                fontSize: 11.5
            )
            pill.leadingDotColor = option.isCurrent ? MultiPalette.success : (isChecked ? MultiPalette.accent : MultiPalette.faint)
            pill.tag = idx
            pill.toolTip = pillTooltip(option)
            pill.menu = makeProfilePillMenu(index: idx)
            pill.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            pill.widthAnchor.constraint(lessThanOrEqualToConstant: 180).isActive = true
            pill.widthAnchor.constraint(greaterThanOrEqualToConstant: 70).isActive = true
            pill.target = self
            pill.action = #selector(toggleProfilePill(_:))
            pill.isEnabled = !busy
            subPillsStack.addArrangedSubview(pill)
        }
    }
    private func pulseChampionFeedback() {
        feedbackTimer?.invalidate(); feedbackTimer = nil
        guard !MultiPalette.reducesMotion else { champCardView.crownPulseIntensity = 0; return }
        champCardView.crownPulseIntensity = 1
        let start = ProcessInfo.processInfo.systemUptime
        feedbackTimer = Timer.scheduledTimer(withTimeInterval: 0.025, repeats: true) { [weak self] timer in
            guard let self, !self.closed else { timer.invalidate(); return }
            let elapsed = (ProcessInfo.processInfo.systemUptime - start) / 0.3
            if MultiPalette.reducesMotion || elapsed >= 1 {
                self.champCardView.crownPulseIntensity = 0
                timer.invalidate(); self.feedbackTimer = nil
            } else {
                let rem = CGFloat(1 - elapsed)
                self.champCardView.crownPulseIntensity = rem * rem
            }
        }
    }
    private func updateChampionCard() {
        if viewMode == .history {
            updateHistoryChampionCard()
            return
        }
        let autopilotSuffix = (patrolSchedule.isArmed && patrolAutoSwitch.state == .on) ? " · 自动托管中" : ""
        // The table stays still during a run, so find the best measured row
        // independently of its current screen position. Never promote an
        // untested arbitrary first row as "最优路由".
        let scoped = activeScopeRows()
        let bestScored = multiRank(scoped).first { $0.eligibleScore != nil }
        let highlighted: MultiRow? = (showFullNodeTable && visibleRows.indices.contains(resultTable.selectedRow))
            ? rows[visibleRows[resultTable.selectedRow]] : nil
        let activeLiveRow: MultiRow? = busy ? scoped.filter { liveProgressByIdentity[$0.identity] != nil }.max(by: {
            (liveProgressByIdentity[$0.identity]?.bytesPerSecond ?? 0) < (liveProgressByIdentity[$1.identity]?.bytesPerSecond ?? 0)
        }) : nil
        let bestProbed: MultiRow? = scoped.filter {
            $0.probeAlive == true && $0.probeLatencyMs != nil && multiAutomaticNodeIsCandidate($0.nodeName)
        }.min { ($0.probeLatencyMs ?? .infinity) < ($1.probeLatencyMs ?? .infinity) }
        let activeID = activeClashNodeIdentity()
        let activeNodeRow: MultiRow? = activeID.flatMap { aid in rows.first(where: { $0.identity == aid }) }
        let hero = bestScored ?? highlighted ?? activeLiveRow ?? bestProbed ?? activeNodeRow
        let hasPendingCrossProfile = (pendingWinner != nil || pendingManual != nil)
        champCardView.isCrossProfileReady = hasPendingCrossProfile && crossProfileReadyDetected
        func styleChampReadyPill(_ text: String, style: MultiClearGlassStyle, ink: NSColor) {
            champReadyLabel.stringValue = text
            champReadyLabel.textColor = ink
            champReadyPillSurface.style = style
        }
        guard let item = hero else {
            champTagLabel?.stringValue = "当前状态" + autopilotSuffix
            targetChampScore = 0; targetChampSpeed = 0
            champScoreLabel.stringValue = "—"
            champNodeLabel.stringValue = selected.isEmpty ? "请先勾选订阅源" : "等待测速"
            let dedupNote = (dedupEnabled && currentDedup.hiddenDuplicateCount > 0) ? "独立" : ""
            champSubLabel.stringValue = selected.isEmpty
                ? "勾选订阅后可一键找到最快的路线"
                : "已就绪 \(scoped.count) 个\(dedupNote)节点 · 点击右上角「帮我找更快的」"
            champSubLabel.toolTip = nil
            champSpeedLabel.stringValue = "—"
            champSpeedLabel.textColor = MultiPalette.faint
            champSpeedUnitLabel.stringValue = "MiB/s"
            champMetaLabel.stringValue = "延迟 —  ·  抖动 —  ·  失败率 —"
            champTelemetryStrip.items = [
                .init(title: "延迟", value: "—", valueColor: MultiPalette.faint),
                .init(title: "抖动", value: "—", valueColor: MultiPalette.faint),
                .init(title: "失败率", value: "—", valueColor: MultiPalette.faint)
            ]
            if switchingProfile {
                styleChampReadyPill("● 正在热切换订阅", style: .clearPrimary, ink: MultiPalette.accent)
            } else if applying {
                styleChampReadyPill("● 正在切换节点", style: .clearPrimary, ink: MultiPalette.accent)
            } else if busy {
                styleChampReadyPill("● 测速运行中", style: .clearPrimary, ink: MultiPalette.accent)
            } else {
                styleChampReadyPill("● 待命就绪", style: .clearSecondary, ink: MultiPalette.muted)
            }
            champQuickSwitchButton.isHidden = true; champRetestButton.isHidden = true
            champSparkline.isHidden = true
            return
        }
        let isCurrentProfile = registry.first(where: { $0.id == item.identity.profile })?.isCurrent ?? false
        let isActiveClashRoute = (activeID == item.identity)
        let activeTag = isActiveClashRoute ? "  ·  使用中" : ""
        let shortSub = compactProfileName(forProfileID: item.identity.profile, fallbackName: item.profileName)
        champNodeLabel.stringValue = multiDisplayNodeName(item.nodeName)
        champNodeLabel.toolTip = item.nodeName
        champSubLabel.toolTip = item.profileName

        if let m = item.measurement {
            champTagLabel?.stringValue = "最优路由" + autopilotSuffix
            champQuickSwitchButton.isHidden = false; champRetestButton.isHidden = false
            if isActiveClashRoute {
                champQuickSwitchButton.title = "已在使用"
                champQuickSwitchButton.symbolName = "checkmark"
                champQuickSwitchButton.glassStyle = .clearSubtle
                champQuickSwitchButton.toolTip = "当前策略组正在使用该节点"
                champQuickSwitchButton.isEnabled = false
            } else {
                champQuickSwitchButton.title = "切换最优"
                champQuickSwitchButton.symbolName = "bolt.fill"
                champQuickSwitchButton.glassStyle = .darkEmeraldPill
                champQuickSwitchButton.toolTip = "一键切换当前策略组至最优节点"
                champQuickSwitchButton.isEnabled = !busy && !groupRefreshInFlight && !switchOutcomeUnknown && selectionPreview != nil
            }
            champRetestButton.isEnabled = !busy && !groupRefreshInFlight && selectionPreview != nil
            champSparkline.isHidden = false
            let newScore = item.eligibleScore ?? m.score ?? 0
            let newSpeed = m.downloadBytesPerSecond / 1_048_576
            if abs(newSpeed - targetChampSpeed) > 0.005 || abs(newScore - targetChampScore) > 0.05 {
                targetChampScore = newScore; targetChampSpeed = newSpeed
                pulseChampionFeedback()
            }
            let scoreText = item.eligibleScore.map { String(format: "%.1f", $0) } ?? (m.score.map { String(format: "%.1f", $0) } ?? "—")
            champScoreLabel.stringValue = scoreText
            champSpeedLabel.stringValue = String(format: "%.2f", newSpeed)
            champSpeedLabel.textColor = MultiPalette.accent
            champSpeedUnitLabel.stringValue = m.timeCapped ? "MiB/s · 稳态" : "MiB/s"
            var deltaSuffix = ""
            if !isActiveClashRoute, let activeRow = activeNodeRow, let am = activeRow.measurement {
                let diff = newSpeed - (am.downloadBytesPerSecond / 1_048_576)
                if diff >= 0.5 {
                    deltaSuffix = String(format: "  ·  比当前快 +%.1f MiB/s", diff)
                }
            }
            champSubLabel.stringValue = "订阅源：\(shortSub)  ·  \(m.nodeType.uppercased())\(activeTag)\(deltaSuffix)"
            let failures = m.headAttempts > 0 ? 100.0 * Double(m.headAttempts - m.headSuccesses) / Double(m.headAttempts) : 100
            champMetaLabel.stringValue = String(format: "延迟 %.1f ms  ·  抖动 %.1f ms  ·  失败率 %.1f%%",
                                                m.latencyMilliseconds, m.jitterMilliseconds, failures)
            let lossColor: NSColor = failures > 20 ? MultiPalette.danger : (failures > 0 ? MultiPalette.warning : MultiPalette.success)
            let latColor: NSColor = m.latencyMilliseconds <= 80 ? MultiPalette.success : (m.latencyMilliseconds >= 260 ? MultiPalette.warning : MultiPalette.text)
            champTelemetryStrip.items = [
                .init(title: "延迟", value: String(format: "%.1f ms", m.latencyMilliseconds), valueColor: latColor),
                .init(title: "抖动", value: String(format: "%.1f ms", m.jitterMilliseconds), valueColor: MultiPalette.text),
                .init(title: "失败率", value: String(format: "%.1f%%", failures), valueColor: lossColor)
            ]
            if let realSamples = completedSpeedSamples[item.identity], realSamples.count >= 2 {
                let peak = max(1.0, realSamples.max() ?? 1.0)
                champSparkline.points = realSamples.map { max(0.12, min(0.96, $0 / peak)) }
                champSparkline.toolTip = "本次实测下载吞吐采样曲线"
            } else {
                let norm = max(0.15, min(0.96, CGFloat(newSpeed / 25)))
                champSparkline.points = [max(0.12, norm * 0.68), max(0.15, norm * 0.82), max(0.14, norm * 0.76),
                                         max(0.18, norm * 0.91), norm, max(0.16, norm * 0.95)]
                champSparkline.toolTip = "当前吞吐量示意，不代表历史曲线"
            }
        } else if busy, let live = liveProgressByIdentity[item.identity] {
            champTagLabel?.stringValue = "正在测速" + autopilotSuffix
            champQuickSwitchButton.isHidden = true; champRetestButton.isHidden = true
            targetChampScore = 0; targetChampSpeed = 0
            if live.phase == .head {
                champScoreLabel.stringValue = "探测"
                champSpeedLabel.stringValue = "…"
                champSpeedLabel.textColor = MultiPalette.accent
                champSpeedUnitLabel.stringValue = "探测延迟中"
                champSubLabel.stringValue = "订阅源：\(shortSub)  ·  正在探测延迟…"
                champSparkline.isHidden = true
            } else {
                let pct = live.expectedBytes > 0 ? min(99, max(0, Int(round(Double(live.receivedBytes) / Double(live.expectedBytes) * 100)))) : 0
                let liveMiB = live.bytesPerSecond / 1_048_576
                champScoreLabel.stringValue = pct > 0 ? "\(pct)%" : "测速"
                champSpeedLabel.stringValue = live.bytesPerSecond > 0 ? String(format: "%.2f", liveMiB) : "…"
                champSpeedLabel.textColor = MultiPalette.accent
                champSpeedUnitLabel.stringValue = "MiB/s"
                champSubLabel.stringValue = "订阅源：\(shortSub)  ·  实时下载 \(multiFormatBytes(live.receivedBytes)) / \(multiFormatBytes(live.expectedBytes))"
                let samples = liveSpeedSamples[item.identity] ?? []
                if samples.count >= 2 {
                    let peak = max(1.0, samples.max() ?? 1.0)
                    champSparkline.points = samples.map { max(0.12, min(0.96, $0 / peak)) }
                    champSparkline.toolTip = "实时下载吞吐采样曲线"
                    champSparkline.isHidden = false
                } else {
                    champSparkline.isHidden = true
                }
            }
            champMetaLabel.stringValue = "延迟 测算中  ·  抖动 测算中  ·  失败率 测算中"
            champTelemetryStrip.items = [
                .init(title: "延迟", value: "测算中", valueColor: MultiPalette.accent),
                .init(title: "抖动", value: "测算中", valueColor: MultiPalette.muted),
                .init(title: "失败率", value: "测算中", valueColor: MultiPalette.muted)
            ]
        } else if item.probeAlive == true, let pLat = item.probeLatencyMs {
            champTagLabel?.stringValue = "探活最快 · 未测下载" + autopilotSuffix
            champQuickSwitchButton.isHidden = false; champRetestButton.isHidden = false
            if isActiveClashRoute {
                champQuickSwitchButton.title = "已在使用"
                champQuickSwitchButton.symbolName = "checkmark"
                champQuickSwitchButton.glassStyle = .clearSubtle
                champQuickSwitchButton.isEnabled = false
            } else {
                champQuickSwitchButton.title = "仅探活·切"
                champQuickSwitchButton.symbolName = "arrow.right"
                champQuickSwitchButton.glassStyle = .clearSecondary
                champQuickSwitchButton.toolTip = "该节点仅完成 0 流量探活、尚未测下载速度，建议先点击「帮我找更快的」"
                champQuickSwitchButton.isEnabled = !busy && !groupRefreshInFlight && !switchOutcomeUnknown && selectionPreview != nil
            }
            champRetestButton.isEnabled = !busy && !groupRefreshInFlight && selectionPreview != nil
            champSparkline.isHidden = true
            targetChampScore = 0; targetChampSpeed = 0
            champScoreLabel.stringValue = "仅探活"
            let rawType = item.probeNodeType ?? item.initialNodeType
            let pType = rawType.map { "  ·  \($0.uppercased())" } ?? ""
            champSubLabel.stringValue = "订阅源：\(shortSub)\(pType)\(activeTag)"
            let latColor: NSColor = pLat <= 80 ? MultiPalette.success : (pLat >= 260 ? MultiPalette.warning : MultiPalette.accent)
            champSpeedLabel.stringValue = String(format: "%.1f", pLat)
            champSpeedLabel.textColor = latColor
            champSpeedUnitLabel.stringValue = "ms · 0流量探活"
            let pJit = item.probeJitterMs ?? 0
            let pLossPct: Double = {
                guard let att = item.probeHeadAttempts, att > 0, let suc = item.probeHeadSuccesses else { return 0 }
                return 100.0 * Double(max(0, att - suc)) / Double(att)
            }()
            let pLossColor: NSColor = pLossPct > 20 ? MultiPalette.danger : (pLossPct > 0 ? MultiPalette.warning : MultiPalette.success)
            champMetaLabel.stringValue = String(format: "0流量探活 %.1f ms  ·  抖动 %.1f ms  ·  失败率 %.0f%%", pLat, pJit, pLossPct)
            champTelemetryStrip.items = [
                .init(title: "抖动", value: String(format: "%.1f ms", pJit), valueColor: MultiPalette.text),
                .init(title: "失败率", value: String(format: "%.0f%%", pLossPct), valueColor: pLossColor),
                .init(title: "吞吐", value: "未测速", valueColor: MultiPalette.warning)
            ]
        } else {
            champTagLabel?.stringValue = (isActiveClashRoute ? "当前连接 · 待测速" : "已选中 · 待测速") + autopilotSuffix
            champQuickSwitchButton.isHidden = isActiveClashRoute || highlighted == nil
            champRetestButton.isHidden = false
            if !champQuickSwitchButton.isHidden {
                champQuickSwitchButton.title = "切换此节点"
                champQuickSwitchButton.symbolName = "arrow.right"
                champQuickSwitchButton.glassStyle = .clearSecondary
                champQuickSwitchButton.isEnabled = !busy && !groupRefreshInFlight && !switchOutcomeUnknown && selectionPreview != nil
            }
            champRetestButton.isEnabled = !busy && !groupRefreshInFlight && selectionPreview != nil
            champSparkline.isHidden = true
            targetChampScore = 0; targetChampSpeed = 0
            champScoreLabel.stringValue = isActiveClashRoute ? "使用中" : "待测"
            let initType = item.initialNodeType.map { "  ·  \($0.uppercased())" } ?? ""
            champSubLabel.stringValue = "订阅源：\(shortSub)\(initType)  ·  \(item.state)\(activeTag)"
            if isActiveClashRoute, let hDelay = lastHealthDelayMs {
                champSpeedLabel.stringValue = String(format: "%.0f", hDelay)
                champSpeedLabel.textColor = MultiPalette.success
                champSpeedUnitLabel.stringValue = "ms · 活跃探测"
            } else {
                champSpeedLabel.stringValue = "—"
                champSpeedLabel.textColor = MultiPalette.faint
                champSpeedUnitLabel.stringValue = "MiB/s"
            }
            champMetaLabel.stringValue = "延迟 —  ·  抖动 —  ·  失败率 —"
            champTelemetryStrip.items = [
                .init(title: "延迟", value: (isActiveClashRoute && lastHealthDelayMs != nil) ? String(format: "%.0f ms", lastHealthDelayMs!) : "—", valueColor: (isActiveClashRoute && lastHealthDelayMs != nil) ? MultiPalette.success : MultiPalette.faint),
                .init(title: "抖动", value: "—", valueColor: MultiPalette.faint),
                .init(title: "失败率", value: "—", valueColor: MultiPalette.faint)
            ]
        }
        if busy {
            if switchingProfile {
                styleChampReadyPill("● 正在热切换订阅", style: .clearPrimary, ink: MultiPalette.accent)
            } else if applying {
                styleChampReadyPill("● 正在切换节点", style: .clearPrimary, ink: MultiPalette.accent)
            } else if probingActive {
                let text = funnelStage == -1 ? "● ① 0流量秒扫中" : "● 秒测延迟中"
                styleChampReadyPill(text, style: .clearPrimary, ink: MultiPalette.accent)
            } else if currentBatch != nil || speedBatchActive {
                let text = funnelStage == 1 ? "● 稳态测速中" : (funnelStage == 2 ? "● 独占复核中" : "● 正在基准测速")
                styleChampReadyPill(text, style: .clearPrimary, ink: MultiPalette.accent)
            } else {
                styleChampReadyPill("● 正在加载配置", style: .clearSecondary, ink: MultiPalette.muted)
            }
        } else if isActiveClashRoute {
            styleChampReadyPill("● 当前使用中", style: .darkEmeraldPill, ink: MultiPalette.success)
        } else if isCurrentProfile {
            styleChampReadyPill("● 同订阅就绪", style: .darkEmeraldPill, ink: MultiPalette.success)
        } else if crossProfileReadyDetected {
            styleChampReadyPill("● 跨订阅已就绪", style: .darkEmeraldPill, ink: MultiPalette.success)
        } else {
            styleChampReadyPill("● 跨订阅需激活", style: .clearSecondary, ink: MultiPalette.warning)
        }
    }
    private func updateDockAndProgressState() {
        if probingActive && probeTotalCount > 0 {
            let frac = CGFloat(min(1.0, Double(probeDoneCount) / Double(probeTotalCount)))
            let pct = Int(round(frac * 100))
            progressView.isHidden = false
            progressView.setFraction(frac)
            progressView.setMeasuring(true, motionPhase: MultiPalette.reducesMotion ? 0 : testingMotionPhase)
            progressView.toolTip = "0 流量秒扫 \(probeDoneCount) / \(probeTotalCount) · 存活 \(probeAliveCount)"
            progressTextLabel.stringValue = "秒扫 \(probeDoneCount)/\(probeTotalCount) · 活 \(probeAliveCount)"
            progressTextLabel.isHidden = false
            startButton.title = (probingActive || funnelStage == -1) ? "秒扫 \(pct)%" : "测速 \(pct)%"
            funnelButton.title = "秒扫 \(pct)%"
            bottomDockSurface.dockVisualState = .racing(progress: frac)
            updateFunnelStepperBadge()
        } else {
            let totalJobs = max(1, runIdentities.count)
            let doneJobs = rows.filter {
                runIdentities.contains($0.identity) && !["等待", "待测速", "未勾选"].contains($0.state)
            }.count
            let measuring = busy && (currentBatch != nil || speedBatchActive) && !runIdentities.isEmpty
            var inFlightWeight = 0.0
            if measuring {
                for row in rows where runIdentities.contains(row.identity) && row.state == "等待" {
                    if let live = liveProgressByIdentity[row.identity] {
                        if live.phase == .head {
                            inFlightWeight += 0.05
                        } else {
                            let ratio = live.expectedBytes > 0 ? min(1.0, max(0.0, Double(live.receivedBytes) / Double(live.expectedBytes))) : 0
                            inFlightWeight += 0.08 + 0.90 * ratio
                        }
                    }
                }
            }
            let hasProgress = measuring || doneJobs > 0
            let rawFrac = measuring
                ? min(doneJobs == totalJobs ? 1.0 : 0.995, (Double(doneJobs) + inFlightWeight) / Double(totalJobs))
                : (hasProgress ? Double(doneJobs) / Double(totalJobs) : 0)
            let frac = CGFloat(rawFrac)
            progressView.isHidden = !hasProgress
            progressView.setFraction(frac)
            progressView.setMeasuring(measuring, motionPhase: MultiPalette.reducesMotion ? 0 : testingMotionPhase)
            if measuring {
                let pct = Int(round(frac * 100))
                progressView.toolTip = "已完成 \(doneJobs) / \(runIdentities.count) 个节点 · 实时进度 \(pct)%"
                progressTextLabel.stringValue = "\(doneJobs)/\(runIdentities.count) · \(pct)%"
                progressTextLabel.isHidden = false
                let stageTag = funnelStage == 1 ? "稳态测速" : (funnelStage == 2 ? "独占复核" : "测速")
                startButton.title = "\(stageTag) \(pct)%"
                funnelButton.title = funnelStage > 0 ? "\(stageTag) \(pct)%" : "测速 \(pct)%"
                bottomDockSurface.dockVisualState = .racing(progress: frac)
            } else {
                progressTextLabel.isHidden = true
                progressView.toolTip = "已处理 \(doneJobs) / \(runIdentities.count) 个节点"
                startButton.title = "开始测速"
                funnelButton.title = "帮我找更快的"
                if pendingWinner != nil || pendingManual != nil {
                    bottomDockSurface.dockVisualState = .crossProfilePending(ready: crossProfileReadyDetected)
                } else if let until = dockConfirmedUntil, Date() < until {
                    bottomDockSurface.dockVisualState = .switchedConfirmed
                } else {
                    bottomDockSurface.dockVisualState = .idle
                }
            }
            updateFunnelStepperBadge()
        }
        let scopedForCounts = activeScopeRows()
        let validCount = scopedForCounts.filter { $0.eligibleScore != nil || ($0.measurement == nil && $0.probeAlive == true) }.count
        let testingCount = scopedForCounts.filter { $0.state == "等待" || $0.state == "探活中" || (busy && runIdentities.contains($0.identity) && $0.measurement == nil && $0.state == "等待") }.count
        let failedCount = scopedForCounts.filter { multiIsFailureState($0.state) || ($0.measurement != nil && $0.eligibleScore == nil) || ($0.measurement == nil && $0.probeAlive == false) }.count
        filterAllButton.title = "全部"
        filterValidButton.title = validCount > 0 ? "仅有效 \(validCount)" : "仅有效"
        filterTestingButton.title = testingCount > 0 ? "测速中 \(testingCount)" : "测速中"
        filterFailedButton.title = failedCount > 0 ? "失败 \(failedCount)" : "失败"
        for (btn, f) in [(filterAllButton, MultiRowStatusFilter.all),
                         (filterValidButton, .validOnly),
                         (filterTestingButton, .testingOnly),
                         (filterFailedButton, .failedOnly)] {
            btn.glassStyle = (statusFilter == f) ? .clearPrimary : .clearSubtle
        }
        if let undo = lastUndoSwitchChoice {
            undoSwitchButton.isHidden = false
            let cleanUndo = multiDisplayNodeName(undo.node)
            let shortUndo = cleanUndo.count > 14 ? String(cleanUndo.prefix(14)) + "…" : cleanUndo
            undoSwitchButton.title = "切回 \(shortUndo)"
            undoSwitchButton.isEnabled = !busy && !groupRefreshInFlight && !switchOutcomeUnknown
        } else {
            undoSwitchButton.isHidden = true
            undoSwitchButton.isEnabled = false
        }
    }

    private func updateFunnelStepperBadge() {
        if probingActive && funnelStage == -1 {
#if !MULTI_UI_TEST
            funnelStepperLabel.stringValue = speedPreset.confirmsTop3Exclusive
                ? "① 0流量秒扫 ● → ② 稳态测速 → ③ 独占复核"
                : "① 0流量秒扫 ● → ② 稳态测速"
#else
            funnelStepperLabel.stringValue = "① 0流量秒扫 ● → ② 1MiB海选 → ③ 独占决选"
#endif
            funnelStepperLabel.isHidden = false
        } else if probingActive {
            funnelStepperLabel.stringValue = "⚡ 0流量并发秒扫 \(probeDoneCount)/\(probeTotalCount)（存活 \(probeAliveCount)）"
            funnelStepperLabel.isHidden = false
        } else if busy && funnelStage == 1 {
#if !MULTI_UI_TEST
            let stage2Suffix = speedPreset.confirmsTop3Exclusive ? " → ③ 独占复核" : ""
            funnelStepperLabel.stringValue = funnelUsedStage0
                ? "① 秒扫✓ → ② 稳态测速 ●\(stage2Suffix)"
                : "① 稳态测速 ●\(speedPreset.confirmsTop3Exclusive ? " → ② 独占复核" : "")"
#else
            funnelStepperLabel.stringValue = funnelUsedStage0 ? "① 秒扫✓ → ② 1MiB海选 ● → ③ 独占决选" : "① 1MiB海选 ● → ② 20MiB独占决选"
#endif
            funnelStepperLabel.isHidden = false
        } else if busy && funnelStage == 2 {
#if !MULTI_UI_TEST
            funnelStepperLabel.stringValue = funnelUsedStage0 ? "① 秒扫✓ → ② 稳态✓ → ③ 独占复核 ●" : "① 稳态✓ → ② 独占复核 ●"
#else
            funnelStepperLabel.stringValue = funnelUsedStage0 ? "① 秒扫✓ → ② 海选✓ → ③ 20MiB独占决选 ●" : "① 海选✓ → ② 20MiB独占决选 ●"
#endif
            funnelStepperLabel.isHidden = false
        } else {
            funnelStepperLabel.stringValue = ""
            funnelStepperLabel.isHidden = true
        }
    }

    private func rebuildRegionChips() {
        let isHistory = (viewMode == .history)
        var counts: [TelemetryNodeRegion: Int] = [:]
        let total: Int
        if isHistory {
            let scoped = historySelectedOnly ? historySummaries.filter { selected.contains($0.identity.profile) } : historySummaries
            total = scoped.count
            for s in scoped {
                counts[telemetryClassifyNodeRegion(s.nodeName), default: 0] += 1
            }
        } else {
            let scoped = activeScopeRows()
            total = scoped.count
            for r in scoped {
                counts[r.region, default: 0] += 1
            }
        }
        let nonOtherRegions = TelemetryNodeRegion.allCases.filter { $0 != .other && (counts[$0] ?? 0) > 0 }
        let showChips = nonOtherRegions.count >= 2
        let showStrip = isHistory ? showChips : (!rows.isEmpty || probingActive)
        regionStripView?.isHidden = !showStrip
        regionStripHeightConstraint?.constant = showStrip ? 26 : 0
        regionStripTopConstraint?.constant = showStrip ? 4 : 0
        if !isHistory && !showChips && showStrip {
            regionStripHintLabel.stringValue = "共 \(total) 个节点 · 点右侧「秒测延迟」可 0 流量快速探活"
            regionStripHintLabel.isHidden = false
        } else {
            regionStripHintLabel.isHidden = true
        }
        if !isHistory && !busy {
            let filterActive = activeRegionFilter != nil || statusFilter != .all ||
                !nodeSearch.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let visibleCandidates = visibleRows.filter { multiAutomaticNodeIsCandidate(rows[$0].nodeName) }
            let targetCount = visibleCandidates.isEmpty ? visibleRows.count : visibleCandidates.count
            let targetSet = Set((visibleCandidates.isEmpty ? visibleRows : visibleCandidates).map { rows[$0].identity })
            let alreadyExact = (nodeSelection == targetSet)
            if filterActive && targetCount > 0 && !alreadyExact {
                selectOnlyFilteredButton.title = "仅勾这 \(targetCount) 项"
                selectOnlyFilteredButton.isHidden = false
                selectOnlyFilteredButton.isEnabled = true
            } else {
                selectOnlyFilteredButton.isHidden = true
            }
            let deadChecked = rows.filter { row in
                guard nodeSelection?.contains(row.identity) == true else { return false }
                return row.probeAlive == false || multiIsFailureState(row.state)
            }.count
            let remainingAliveChecked = (nodeSelection?.count ?? 0) - deadChecked
            if deadChecked > 0 && remainingAliveChecked > 0 {
                uncheckDeadButton.title = "剔除 \(deadChecked) 死节点"
                uncheckDeadButton.isHidden = false
                uncheckDeadButton.isEnabled = true
            } else {
                uncheckDeadButton.isHidden = true
            }
        } else {
            selectOnlyFilteredButton.isHidden = true
            uncheckDeadButton.isHidden = true
        }
        let currentFilter = isHistory ? historyRegionFilter : activeRegionFilter
        if let cf = currentFilter, !showChips || (counts[cf] ?? 0) == 0 {
            if isHistory { historyRegionFilter = nil } else { activeRegionFilter = nil }
        }
        let effectiveFilter = isHistory ? historyRegionFilter : activeRegionFilter
        let keyParts: [String] = [
            isHistory ? "H" : "L",
            showChips ? "1" : "0",
            effectiveFilter?.rawValue ?? "all",
            "\(total)"
        ] + nonOtherRegions.map { "\($0.rawValue):\(counts[$0] ?? 0)" }
        let newKey = keyParts.joined(separator: "|")
        guard newKey != renderedRegionChipKey else { return }
        renderedRegionChipKey = newKey
        for v in regionChipsStack.arrangedSubviews {
            regionChipsStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        guard showChips else { return }
        let allBtn = MultiClearGlassButton(title: "全部 \(total)", style: effectiveFilter == nil ? .clearPrimary : .clearSubtle, height: 21, hPadding: 7.5, fontSize: 10.5)
        allBtn.identifier = NSUserInterfaceItemIdentifier("all")
        allBtn.target = self; allBtn.action = #selector(selectRegionChip(_:))
        regionChipsStack.addArrangedSubview(allBtn)
        for region in nonOtherRegions {
            let c = counts[region] ?? 0
            let title = "\(region.chipTitle) \(c)"
            let btn = MultiClearGlassButton(title: title, style: effectiveFilter == region ? .clearPrimary : .clearSubtle, height: 21, hPadding: 7.5, fontSize: 10.5)
            btn.identifier = NSUserInterfaceItemIdentifier(region.rawValue)
            btn.target = self; btn.action = #selector(selectRegionChip(_:))
            btn.toolTip = "仅显示 \(region.label) 地区节点（再次点击恢复全部）"
            regionChipsStack.addArrangedSubview(btn)
        }
    }

    @objc private func selectRegionChip(_ sender: NSButton) {
        let raw = sender.identifier?.rawValue ?? "all"
        let chosen: TelemetryNodeRegion? = (raw == "all") ? nil : TelemetryNodeRegion(rawValue: raw)
        if !MultiPalette.reducesMotion, let layer = resultTable.superview?.layer {
            let tr = CATransition()
            tr.type = .fade
            tr.duration = 0.12
            tr.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1.0, 0.32, 1.0)
            layer.add(tr, forKey: "regionFilterFade")
        }
        if viewMode == .history {
            historyRegionFilter = (historyRegionFilter == chosen) ? nil : chosen
            reloadVisibleHistoryRows()
        } else {
            activeRegionFilter = (activeRegionFilter == chosen) ? nil : chosen
            reloadVisibleRows()
        }
        updateControls()
    }

    @objc private func selectOnlyFilteredNodes(_ sender: Any?) {
        guard !busy, viewMode == .live, !visibleRows.isEmpty else { return }
        let visibleCandidates = visibleRows.filter { multiAutomaticNodeIsCandidate(rows[$0].nodeName) }
        let chosen = visibleCandidates.isEmpty ? visibleRows : visibleCandidates
        nodeSelection = Set(chosen.map { rows[$0].identity })
        pendingWinner = nil; pendingManual = nil; manualSwitchDisarmedSchedule = false
        disarm("节点勾选已变化，定时已停止。")
        reloadVisibleRows(preserving: highlightedIdentity())
        status.stringValue = "已仅勾选当前筛选出的 \(chosen.count) 个节点（其余已自动取消）。"
        updateControls()
    }

    @objc private func uncheckDeadNodes(_ sender: Any?) {
        guard !busy, viewMode == .live, var sel = nodeSelection else { return }
        let deadIDs = Set(rows.filter { row in
            sel.contains(row.identity) &&
                (row.probeAlive == false || ["无效", "不可用", "秒扫不可用", "初筛无效"].contains(row.state))
        }.map(\.identity))
        guard !deadIDs.isEmpty, sel.count > deadIDs.count else { return }
        sel.subtract(deadIDs)
        nodeSelection = sel
        pendingWinner = nil; pendingManual = nil; manualSwitchDisarmedSchedule = false
        disarm("节点勾选已变化，定时已停止。")
        reloadVisibleRows(preserving: highlightedIdentity())
        status.stringValue = "已从勾选列表剔除 \(deadIDs.count) 个不可用节点，剩余 \(sel.count) 个待测节点。"
        updateControls()
    }
    private func tickUIMotion() {
        guard !closed else { return }
        if schedule.isArmed, let nextFire = schedule.nextFire {
            let remaining = max(0, Int(ceil(nextFire.timeIntervalSince(TestSchedule.monotonicNow()))))
            let mins = remaining / 60
            let secs = remaining % 60
            let title = intervalPopup.titleOfSelectedItem ?? ""
            scheduleStatus.stringValue = String(format: "下次 %02d:%02d（每 %@）", mins, secs, title)
            scheduleButton.toolTip = scheduleStatus.stringValue
        }
        if patrolSchedule.isArmed {
            updatePatrolStatusText()
        }
        if !busy && !groupRefreshInFlight, (pendingWinner != nil || pendingManual != nil) {
            let targetUID = pendingWinner?.profile.option.id ?? pendingManual?.profile.option.id
            if let targetUID = targetUID {
                let currentUID = (try? ProfileRegistry.options(root: root))?.first(where: { $0.isCurrent })?.id
                let nowReady = (currentUID == targetUID)
                if nowReady != crossProfileReadyDetected {
                    crossProfileReadyDetected = nowReady
                    bottomDockSurface.dockVisualState = .crossProfilePending(ready: nowReady)
                    champCardView.isCrossProfileReady = nowReady
                }
            }
        } else if crossProfileReadyDetected {
            crossProfileReadyDetected = false
        }
        if let until = dockConfirmedUntil, Date() >= until {
            dockConfirmedUntil = nil
            updateDockAndProgressState()
        }
        updateTrayMenu()
    }
    private func updateControls() {
        let count = selectionPreview == nil ? 0 : (nodeSelection?.count ?? 0)
        let hasNodes = selectionPreview != nil && count > 0
        let hasPreviewRows = selectionPreview != nil && !rows.isEmpty
        let isHistory = (viewMode == .history)
        if isHistory {
            let empty = historyVisibleIndices.isEmpty
            emptyStateLabel.stringValue = historySummaries.isEmpty ? "暂无长效历史记录（完成测速或巡检后自动归档）" : "当前筛选没有匹配节点"
            emptyStateLabel.isHidden = !empty
            emptyStateStack.isHidden = !empty
            if empty {
                if historySummaries.isEmpty {
                    emptyStateIconView.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 17, weight: .semibold))
                    emptyStateActionMode = 5
                    emptyStateHintLabel.stringValue = "完成一次测速或开启智能巡检后，节点长期表现将自动归档于此"
                    emptyStateHintLabel.isHidden = false
                    emptyStatePrimaryButton.title = "返回实时测速"
                    emptyStatePrimaryButton.isHidden = false
                    emptyStateSecondaryButton.isHidden = true
                } else {
                    emptyStateIconView.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 17, weight: .semibold))
                    emptyStateActionMode = 4
                    emptyStateHintLabel.stringValue = "当前搜索词、时间窗口或「仅已勾选订阅」条件下暂无结果"
                    emptyStateHintLabel.isHidden = false
                    emptyStatePrimaryButton.title = "重置筛选条件"
                    emptyStatePrimaryButton.isHidden = false
                    emptyStateSecondaryButton.isHidden = true
                }
            }
        } else {
            let empty = visibleRows.isEmpty
            emptyStateLabel.stringValue = busy ? "正在读取订阅和节点…" :
                (selectionPreview == nil ? (selected.isEmpty ? "请先勾选订阅源" : "所选订阅节点读取失败") : "当前筛选没有节点")
            emptyStateLabel.isHidden = !empty
            emptyStateStack.isHidden = !empty
            if empty {
                if busy {
                    emptyStateIconView.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 17, weight: .semibold))
                    emptyStateActionMode = 0
                    emptyStateHintLabel.isHidden = true
                    emptyStatePrimaryButton.isHidden = true
                    emptyStateSecondaryButton.isHidden = true
                } else if selectionPreview == nil {
                    emptyStateIconView.image = NSImage(systemSymbolName: (registry.isEmpty || !selected.isEmpty) ? "exclamationmark.triangle" : "network", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 17, weight: .semibold))
                    if registry.isEmpty {
                        emptyStateActionMode = 3
                        emptyStateHintLabel.stringValue = "未检测到本地订阅，请确认 Clash Verge 已导入订阅后刷新"
                        emptyStateHintLabel.isHidden = false
                        emptyStatePrimaryButton.title = "刷新订阅列表"
                        emptyStatePrimaryButton.isHidden = false
                        emptyStateSecondaryButton.isHidden = true
                    } else if !selected.isEmpty {
                        emptyStateActionMode = 3
                        emptyStateHintLabel.stringValue = previewFailureReason ?? "当前已选订阅格式不兼容或无有效节点；可取消勾选异常订阅或刷新重试"
                        emptyStateHintLabel.isHidden = false
                        emptyStatePrimaryButton.title = "刷新订阅列表"
                        emptyStatePrimaryButton.isHidden = false
                        emptyStateSecondaryButton.title = "全选全部订阅"
                        emptyStateSecondaryButton.isHidden = registry.count <= 1
                    } else if registry.contains(where: { $0.isCurrent }) {
                        emptyStateActionMode = 1
                        emptyStateHintLabel.stringValue = "支持多订阅并发基准测速、两段优选与安全热切换"
                        emptyStateHintLabel.isHidden = false
                        emptyStatePrimaryButton.title = "勾选当前订阅"
                        emptyStatePrimaryButton.isHidden = false
                        emptyStateSecondaryButton.title = "全选全部订阅"
                        emptyStateSecondaryButton.isHidden = registry.count <= 1
                    } else {
                        emptyStateActionMode = 2
                        emptyStateHintLabel.stringValue = "支持多订阅并发基准测速、两段优选与安全热切换"
                        emptyStateHintLabel.isHidden = false
                        emptyStatePrimaryButton.title = "全选订阅"
                        emptyStatePrimaryButton.isHidden = false
                        emptyStateSecondaryButton.isHidden = true
                    }
                } else {
                    emptyStateIconView.image = NSImage(systemSymbolName: "line.3.horizontal.decrease.circle", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 17, weight: .semibold))
                    emptyStateActionMode = 4
                    emptyStateHintLabel.stringValue = "当前搜索或状态筛选条件下无匹配节点"
                    emptyStateHintLabel.isHidden = false
                    emptyStatePrimaryButton.title = "重置筛选条件"
                    emptyStatePrimaryButton.isHidden = false
                    emptyStateSecondaryButton.isHidden = true
                }
            }
        }
        let readyForAction = !busy && !groupRefreshInFlight
        selectAllProfilesButton.isEnabled = !busy && selected.count < registry.count
        clearProfilesButton.isEnabled = !busy && !selected.isEmpty
        refreshButton.isEnabled = !busy
        let historyTargets = isHistory ? selectedHistoryTargets().filter { canResolveRegistryOption(for: $0) } : []
        let hasHistoryBatch = isHistory && (!historySelection.isEmpty || resultTable.selectedRowIndexes.count > 1) && !historyTargets.isEmpty
        funnelButton.isEnabled = readyForAction && (hasNodes || hasHistoryBatch)
        loadTestButton.isEnabled = readyForAction && (hasNodes || hasHistoryBatch)
        probeButton.isEnabled = readyForAction && !isHistory && hasPreviewRows
        probeButton.isHidden = isHistory
        if isHistory {
            let canActOnHistoryRow = readyForAction && !switchOutcomeUnknown &&
                historyVisibleIndices.indices.contains(resultTable.selectedRow) &&
                canResolveRegistryOption(for: historySummaries[historyVisibleIndices[resultTable.selectedRow]])
            switchResultButton.isEnabled = canActOnHistoryRow
        } else {
            switchResultButton.isEnabled = readyForAction && !switchOutcomeUnknown && selectionPreview != nil && visibleRows.indices.contains(resultTable.selectedRow)
        }
        topNBox.isEnabled = !busy && !visibleRows.isEmpty
        selectTopNButton.isEnabled = !busy && !visibleRows.isEmpty
        selectShownButton.isEnabled = !busy && !visibleRows.isEmpty; clearShownButton.isEnabled = !busy && !visibleRows.isEmpty
        nodeSearch.isEnabled = !busy && selectionPreview != nil
        for btn in [filterAllButton, filterValidButton, filterTestingButton, filterFailedButton] {
            btn.isEnabled = selectionPreview != nil
        }
        groupPopup.isEnabled = readyForAction && groupContext != nil; refreshGroupsButton.isEnabled = readyForAction && selectionPreview != nil
        let estimateCount = (funnelStage == 2 ? funnelPromotedSelection?.count : nil) ?? count
        nodeCount.stringValue = formattedNodeCountSummary(checkedCount: count)
        if estimateCount == 0 || selectionPreview == nil {
            trafficEstimate.stringValue = "预计最大下载：—（不含 HEAD 请求）"
            trafficEstimate.textColor = MultiPalette.muted
            trafficEstimate.toolTip = nil
        } else if let (options, _) = chosenOptions() {
            let total = Double(estimateCount) * Double(options.downloadBytes) / 1_048_576
            let scopeText = funnelStage == 2 ? "二阶段加压 \(estimateCount) 晋级节点" : "\(estimateCount) 节点"
            let sizeText = total >= 1024.0
                ? String(format: "%.2f GiB", total / 1024.0)
                : String(format: "%.2f MiB", total)
            if total >= 500.0 && funnelStage != 2 {
                trafficEstimate.stringValue = "预计最大下载：\(scopeText) ≈ \(sizeText) · 建议改用智能优选"
                trafficEstimate.textColor = MultiPalette.warning
                trafficEstimate.toolTip = "当前勾选节点预计下载量较大（约 \(sizeText)，不含 HEAD 请求）；建议先点「秒测延迟」或使用「智能两段优选」省流"
            } else {
                trafficEstimate.stringValue = "预计最大下载：\(scopeText) ≈ \(sizeText)（不含 HEAD 请求）"
                trafficEstimate.textColor = MultiPalette.muted
                trafficEstimate.toolTip = "估算最大下载流量（不含轻量 HEAD 探测开销）"
            }
        }
        if busy { profileTable.deselectAll(nil) }
        if busy != displayedBusyState {
            displayedBusyState = busy
            resultTable.reloadData()
        }
        parallelBox.isEnabled = !busy; sizePopup.isEnabled = !busy; modePopup.isEnabled = !busy
        intervalPopup.isEnabled = !busy
        patrolQuotaPopup.isEnabled = !busy
        patrolAutoSwitch.isEnabled = !busy && !switchOutcomeUnknown
        scheduleButton.isEnabled = schedule.isArmed || (readyForAction && hasNodes)
        patrolButton.isEnabled = patrolSchedule.isArmed || (readyForAction && hasPreviewRows)
        startButton.isEnabled = readyForAction && (hasNodes || hasHistoryBatch); stopButton.isEnabled = busy && !cancelled
        autoSwitch.isEnabled = !busy && !switchOutcomeUnknown
        copyButton.isEnabled = isHistory ? !historyVisibleIndices.isEmpty : !rows.isEmpty
        liveModeButton.glassStyle = isHistory ? .clearSubtle : .clearPrimary
        historyModeButton.glassStyle = isHistory ? .clearPrimary : .clearSubtle
        tableToolbarView?.isHidden = isHistory
        historyToolbarView?.isHidden = !isHistory
        let histCheckedVisible = historyVisibleIndices.filter { historySelection.contains(historySummaries[$0].identity) }.count
        historyCountLabel.stringValue = histCheckedVisible > 0 ? "已选 \(histCheckedVisible) / \(historyVisibleIndices.count)" : "\(historyVisibleIndices.count) 候选"
        historySelectAllButton.isEnabled = !busy && !historyVisibleIndices.isEmpty && histCheckedVisible < historyVisibleIndices.count
        historyClearSelectionButton.isEnabled = !busy && !historySelection.isEmpty
        for (btn, w) in [(historyWin24hButton, TelemetryWindow.hours24),
                         (historyWin7dButton, .days7),
                         (historyWin30dButton, .days30),
                         (historyWinPeakButton, .peakHours)] {
            btn.glassStyle = (historyWindow == w) ? .clearPrimary : .clearSubtle
        }
        historySelectedOnlyButton.glassStyle = historySelectedOnly ? .clearPrimary : .clearSecondary
        historySelectedOnlyButton.isEnabled = !selected.isEmpty
        clearHistoryButton.isEnabled = !busy && !historySummaries.isEmpty
        scheduleStatus.textColor = schedule.isArmed ? MultiPalette.accent : MultiPalette.muted

        // Sync Option-2 calm home controls: dedup pill, 3-tier presets, drawer, recommendation deck vs full table
        applyAdvancedDrawerVisibility()
        let scopedRows = activeScopeRows()
        let hiddenDups = currentDedup.hiddenDuplicateCount
        if dedupEnabled {
            dedupToggleButton.title = hiddenDups > 0 ? "已合并 \(hiddenDups) 重复" : "去重已开"
            dedupToggleButton.glassStyle = .clearPrimary
        } else {
            dedupToggleButton.title = hiddenDups > 0 ? "未去重（\(hiddenDups) 重复）" : "去重已关"
            dedupToggleButton.glassStyle = .clearSecondary
        }
        dedupToggleButton.isEnabled = !busy && !rows.isEmpty
        for (btn, preset) in [(presetEcoButton, MultiSpeedPreset.eco),
                              (presetBalancedButton, .balanced),
                              (presetAccurateButton, .accurate)] {
            btn.glassStyle = (speedPreset == preset) ? .clearPrimary : .clearSubtle
            btn.isEnabled = !busy
        }
        let candCount = scopedRows.filter { multiAutomaticNodeIsCandidate($0.nodeName) }.count
        if scopedRows.isEmpty {
            recommendForecastLabel.stringValue = "先勾选订阅即可估算耗时与流量"
        } else {
            recommendForecastLabel.stringValue = "\(speedPreset.shortTitle)模式 · \(speedPreset.estimateSummary(candidateCount: max(1, candCount)))"
        }
        funnelButton.toolTip = "\(speedPreset.shortTitle)优选：自动去重后 0 流量秒扫 → 前 \(min(max(1, candCount), speedPreset.stage1Limit)) 名 \(speedPreset.steadySeconds) 秒稳态测速（\(speedPreset.estimateSummary(candidateCount: max(1, candCount)))）"
        let showRecommend = !isHistory && !showFullNodeTable
        recommendDeckSurface.isHidden = !showRecommend
        tableCardView?.isHidden = showRecommend
        switchResultButton.isHidden = showRecommend
        recommendProbeButton.isEnabled = readyForAction && hasPreviewRows
        expandTableButton.isEnabled = true
        collapseTableButton.isEnabled = true
        let verifiedCount = scopedRows.filter { $0.eligibleScore != nil }.count
        if verifiedCount > 0 {
            recommendTitleLabel.stringValue = "推荐节点（已验证 Top 5）"
            recommendSummaryLabel.stringValue = "已测 \(verifiedCount) / \(scopedRows.count) 独立节点"
        } else {
            let aliveProbed = scopedRows.filter { $0.probeAlive == true }.count
            if aliveProbed > 0 {
                recommendTitleLabel.stringValue = "探活候选（尚未测下载）"
                recommendSummaryLabel.stringValue = "存活 \(aliveProbed) / \(scopedRows.count) 节点"
            } else {
                recommendTitleLabel.stringValue = "推荐节点"
                recommendSummaryLabel.stringValue = dedupEnabled && hiddenDups > 0
                    ? "\(scopedRows.count) 独立节点（已合并 \(hiddenDups) 重复）"
                    : "\(scopedRows.count) 个节点"
            }
        }
        recommendFooterButton.title = dedupEnabled && hiddenDups > 0
            ? "展开全部 \(scopedRows.count) 个独立节点明细（已合并 \(hiddenDups) 重复 · 含搜索与地区筛选）"
            : "展开全部 \(scopedRows.count) 个节点明细（含搜索、地区筛选与勾选控制）"

        updatePatrolStatusText()
        updateDockAndProgressState()
        rebuildRegionChips()
        rebuildSubscriptionPills()
        updateChampionCard()
        rebuildRecommendCards()
        updateTrayMenu()
        profileTable.reloadData()
    }
    private func chosenOptions() -> (MultiBatchOptions, Int)? {
        guard let parallel = Int(parallelBox.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)),
              (1...10).contains(parallel), sizeValues.indices.contains(sizePopup.indexOfSelectedItem) else { return nil }
        let quick = modePopup.indexOfSelectedItem == 0
        return (MultiBatchOptions(downloadBytes: sizeValues[sizePopup.indexOfSelectedItem], streams: quick ? 2 : 4,
                                  latencyTimeout: "3s", downloadTimeout: "3s"), parallel)
    }
    private func describe(_ batch: MultiPreparedBatch) -> String? {
        let profiles = batch.profiles.map { "• \($0.option.name)（UID：\($0.option.uid)，\($0.names.count) 个节点）" }.joined(separator: "\n")
        guard profiles.utf8.count <= 12_000 else { return nil }
        let perNode = sizeLabels[sizeValues.firstIndex(of: batch.options.downloadBytes)!]
        let totalMiB = Double(batch.requestedBytes) / 1_048_576
        return "订阅：\n\(profiles)\n共 \(batch.jobCount) 个节点，每节点 \(perNode)，目标总下载约 \(String(format: "%.2f", totalMiB)) MiB；另有 HEAD 请求。此估算不是流量硬上限。\n全局并行上限 \(batch.parallel)，每节点 \(batch.options.streams) 条下载流。"
    }
    private func showWarning(_ title: String, _ message: String) {
        let alert = NSAlert(); alert.alertStyle = .warning; alert.messageText = title; alert.informativeText = message; alert.runModal()
    }
    private func prepare(nodeSelection overrideSelection: Set<MultiIdentity>? = nil,
                         statusMessage: String = "正在本地检查订阅快照…",
                         completion: @escaping (MultiPreparedBatch?) -> Void) {
        guard let (options, parallel) = chosenOptions() else {
            status.stringValue = "并行数无效，请输入 1 到 10 的整数。"; completion(nil); return
        }
        guard let nodeSelection = overrideSelection ?? self.nodeSelection, !nodeSelection.isEmpty,
              let preview = self.selectionPreview else {
            status.stringValue = "请先在测速列表中勾选至少一个节点。"; completion(nil); return
        }
        let root = self.root, registry = self.registry, selected = self.selected
        busy = true; updateControls(); status.stringValue = statusMessage
        DispatchQueue.global(qos: .userInitiated).async {
            let prepared = try? multiPrepare(root: root, registry: registry, selected: selected, options: options,
                                             parallel: parallel, nodeSelection: nodeSelection)
            let batch: MultiPreparedBatch?
            if let prepared = prepared, multiSameSnapshots(preview, prepared) {
                batch = prepared
            } else { batch = nil }
            DispatchQueue.main.async { completion(batch) }
        }
    }
    private func loadNodePreview() {
        guard !busy, !closed, !selected.isEmpty else { return }
        cancelled = false; previewFailureReason = nil; busy = true; updateControls(); status.stringValue = "正在本地读取节点列表，不会测速…"
        let root = self.root, registry = self.registry, selected = self.selected
        let previewOptions = MultiBatchOptions(downloadBytes: 256 * 1024, streams: 2,
                                               latencyTimeout: "3s", downloadTimeout: "3s")
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome: Result<MultiPreparedBatch, Error>
            do {
                let batch = try multiPrepare(root: root, registry: registry, selected: selected,
                                             options: previewOptions, parallel: 1, previewOnly: true)
                outcome = .success(batch)
            } catch {
                outcome = .failure(error)
            }
            DispatchQueue.main.async {
                guard !self.closed else { return }
                self.busy = false
                guard !self.cancelled, self.selected == selected else {
                    self.rows = []; self.visibleRows = []; self.nodeSelection = nil; self.selectionPreview = nil
                    self.previewFailureReason = nil
                    self.resultTable.reloadData(); self.updateControls()
                    self.status.stringValue = "节点列表不可用或操作已停止；未测速。"; return
                }
                let batch: MultiPreparedBatch
                switch outcome {
                case let .failure(error):
                    self.rows = []; self.visibleRows = []; self.nodeSelection = nil; self.selectionPreview = nil
                    let detail = (error as? MultiUIError)?.previewFailureMessage
                        ?? "当前已选订阅格式不兼容或无有效节点；可取消勾选异常订阅或刷新重试"
                    self.previewFailureReason = detail
                    self.resultTable.reloadData(); self.updateControls()
                    self.status.stringValue = "节点读取失败：\(detail)"; return
                case let .success(prepared):
                    self.previewFailureReason = nil
                    batch = prepared
                }
                self.clearSortColumn()
                if self.patrolSchedule.isArmed { self.disarmPatrol("订阅列表已重新加载，智能巡检已停止。") }
                self.selectionPreview = batch
                var freshRows = multiPreviewRows(batch)
                let restoredCount = self.rehydrateSessionCache(into: &freshRows)
                self.rows = restoredCount > 0 ? multiRank(freshRows) : freshRows
                self.recomputeDedupMetadata()
                self.activeRegionFilter = nil
                let hidden = self.dedupEnabled ? self.currentDedup.hiddenIDs : []
                self.nodeSelection = multiDefaultNodeSelection(self.rows, hiddenIdentities: hidden)
                let scopedCount = self.activeScopeRows().count
                let dupSaved = self.dedupEnabled ? self.currentDedup.hiddenDuplicateCount : 0
                let skippedMeta = max(0, scopedCount - (self.nodeSelection?.count ?? 0))
                self.reloadVisibleRows()
                var parts: [String] = ["已载入 \(scopedCount) 个\(dupSaved > 0 ? "独立" : "")节点"]
                if dupSaved > 0 { parts.append("已合并 \(dupSaved) 个重复节点") }
                if restoredCount > 0 { parts.append("保留 \(restoredCount) 条本次测速记录") }
                if skippedMeta > 0 { parts.append("已跳过 \(skippedMeta) 个信息项") }
                self.status.stringValue = parts.joined(separator: "，") + "。"
                self.updateControls(); self.refreshGroups(nil)
            }
        }
    }

    private func highlightedIdentity() -> MultiIdentity? {
        guard visibleRows.indices.contains(resultTable.selectedRow) else { return nil }
        return rows[visibleRows[resultTable.selectedRow]].identity
    }
    private func syncSortHeaderIndicators() {
        let activeCol = (viewMode == .history) ? historySortColumn : sortColumnIdentifier
        let activeAsc = (viewMode == .history) ? historySortAscending : sortColumnAscending
        for col in resultTable.tableColumns {
            guard let cell = col.headerCell as? MultiTableHeaderCell else { continue }
            if let active = activeCol, col.identifier.rawValue == active {
                cell.sortDirection = activeAsc ? 1 : -1
            } else {
                cell.sortDirection = 0
            }
        }
        resultTable.headerView?.needsDisplay = true
    }
    private func clearSortColumn() {
        sortColumnIdentifier = nil
        sortColumnAscending = false
        syncSortHeaderIndicators()
    }
    private func reloadVisibleRows(preserving desired: MultiIdentity? = nil) {
        if viewMode == .history {
            reloadVisibleHistoryRows()
            return
        }
        reloadingVisibleRows = true
        defer { reloadingVisibleRows = false }
        let highlighted = desired ?? highlightedIdentity()
        let activeTesting: Set<MultiIdentity> = busy ? Set(rows.filter { runIdentities.contains($0.identity) && $0.state == "等待" }.map(\.identity)) : []
        let hidden = dedupEnabled ? currentDedup.hiddenIDs : []
        visibleRows = multiVisibleRows(rows, query: nodeSearch.stringValue, statusFilter: statusFilter,
                                       activeIdentities: activeTesting, sortColumn: busy ? nil : sortColumnIdentifier,
                                       sortAscending: sortColumnAscending, regionFilter: activeRegionFilter,
                                       hiddenIdentities: hidden)
        resultTable.reloadData()
        if let highlighted = highlighted, let row = visibleRows.firstIndex(where: { rows[$0].identity == highlighted }) {
            resultTable.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else { resultTable.deselectAll(nil) }
        nodeCount.stringValue = formattedNodeCountSummary(checkedCount: nodeSelection?.count ?? 0)
        updateChampionCard()
        rebuildRecommendCards()
    }
    private func formattedNodeCountSummary(checkedCount: Int) -> String {
        let total = activeScopeRows().count
        if total > 0 && visibleRows.count != total {
            return "筛出 \(visibleRows.count) · 已勾 \(checkedCount)/\(total)"
        }
        return "已勾选 \(checkedCount) / \(total)"
    }
    @objc private func statusFilterChanged(_ sender: NSButton) {
        guard let filter = MultiRowStatusFilter(rawValue: sender.tag) else { return }
        statusFilter = filter
        reloadVisibleRows()
        updateControls()
    }
    func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
        guard tableView === resultTable, !busy else { return }
        let id = tableColumn.identifier.rawValue
        guard ["rank", "profile", "node", "type", "speed", "latency", "failure", "jitter", "score"].contains(id) else { return }
        if viewMode == .history {
            let defaultAsc = ["rank", "profile", "node", "type", "latency"].contains(id)
            if historySortColumn == id {
                if historySortAscending == defaultAsc {
                    historySortAscending = !defaultAsc
                } else {
                    historySortColumn = nil
                    historySortAscending = false
                }
            } else {
                historySortColumn = id
                historySortAscending = defaultAsc
            }
            syncSortHeaderIndicators()
            reloadVisibleHistoryRows()
            return
        }
        let defaultAsc = ["rank", "profile", "node", "type", "latency", "failure", "jitter"].contains(id)
        if sortColumnIdentifier == id {
            if sortColumnAscending == defaultAsc {
                sortColumnAscending = !defaultAsc
            } else {
                sortColumnIdentifier = nil
                sortColumnAscending = false
            }
        } else {
            sortColumnIdentifier = id
            sortColumnAscending = defaultAsc
        }
        syncSortHeaderIndicators()
        reloadVisibleRows()
    }
    @objc private func filterNodes(_ sender: Any?) {
        guard !busy else { return }; reloadVisibleRows(); updateControls()
    }
    private func changeNodeSelection(_ identities: [MultiIdentity], checked: Bool) {
        guard !busy, var selection = nodeSelection else { return }
        for identity in identities {
            if checked { selection.insert(identity) } else { selection.remove(identity) }
        }
        guard selection != nodeSelection else { return }
        nodeSelection = selection; pendingWinner = nil; pendingManual = nil; manualSwitchDisarmedSchedule = false
        disarm("节点勾选已变化，定时已停止。")
        reloadVisibleRows(); updateControls()
    }
    @objc private func toggleNode(_ sender: MultiNodeCheckbox) {
        guard let identity = sender.nodeIdentity, rows.contains(where: { $0.identity == identity }) else { return }
        changeNodeSelection([identity], checked: sender.state == .on)
    }
    @objc private func selectTopNNodes(_ sender: Any?) {
        guard !busy, selectionPreview != nil, !visibleRows.isEmpty else { return }
        guard let count = Int(topNBox.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)),
              let updated = multiSelectTopN(rows: rows, visibleRows: visibleRows, count: count) else {
            status.stringValue = "前 N 项数量无效，请输入 1 到 2000 的整数。"
            return
        }
        if updated != nodeSelection {
            nodeSelection = updated; pendingWinner = nil; pendingManual = nil; manualSwitchDisarmedSchedule = false
            disarm("节点勾选已变化，定时已停止。")
        }
#if !MULTI_UI_TEST
        saveErgonomicPreferences()
#endif
        cascadeHighlightedIdentities = updated
        reloadVisibleRows(); updateControls()
        for (visIdx, rowIdx) in visibleRows.enumerated() where rows.indices.contains(rowIdx) && updated.contains(rows[rowIdx].identity) {
            if let rv = resultTable.rowView(atRow: visIdx, makeIfNecessary: false) as? MultiResultRowView {
                rv.triggerFlash(success: false, duration: 0.55)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(600)) { [weak self] in
            guard let self = self, !self.closed else { return }
            self.cascadeHighlightedIdentities.removeAll()
            let visibleRange = self.resultTable.rows(in: self.resultTable.visibleRect)
            if visibleRange.length > 0 {
                for r in visibleRange.location..<(visibleRange.location + visibleRange.length) {
                    (self.resultTable.rowView(atRow: r, makeIfNecessary: false) as? MultiResultRowView)?.isCascadeHighlighted = false
                }
            }
        }
        status.stringValue = "已勾选当前列表前 \(updated.count) 个节点。"
    }
    @objc private func selectShownNodes(_ sender: Any?) {
        changeNodeSelection(visibleRows.map { rows[$0].identity }, checked: true)
    }
    @objc private func clearShownNodes(_ sender: Any?) {
        changeNodeSelection(visibleRows.map { rows[$0].identity }, checked: false)
    }
    private func invalidateGroups() {
        groupGeneration &+= 1; groupRefreshInFlight = false; groupContext = nil
        groupPopup.removeAllItems(); groupPopup.addItem(withTitle: "请选择当前订阅策略组")
    }
    @objc private func groupChanged(_ sender: Any?) {
        guard !busy else { return }
        disarm("策略组已变化，定时已停止。")
        if let capture = selectedGroupCapture() {
            status.stringValue = "策略组：\(capture.groupName)；当前：\(capture.now)。点击切换即执行。"
        }
        refreshActiveNodeVisuals()
        updateControls()
#if !MULTI_UI_TEST
        continuePendingSwitchIfNeeded()
#endif
    }
    private func selectedGroupCapture() -> MultiSwitchCapture? {
        guard let context = groupContext, groupPopup.indexOfSelectedItem > 0 else { return nil }
        let index = groupPopup.indexOfSelectedItem - 1
        guard context.groups.indices.contains(index) else { return nil }
        let group = context.groups[index]
        return MultiSwitchCapture(controller: context.controller, profile: context.profile, groupName: group.name, now: group.now)
    }
    @objc private func refreshGroups(_ sender: Any?) {
        guard !busy, !closed, let preview = selectionPreview else { return }
        // Only a post-switch refresh may retain an existing recurring grant.
        let postSwitch = (sender as? Bool) == true
        if groupRefreshInFlight { return }
        let previous = selectedGroupCapture()
        let previousStatus = postSwitch ? status.stringValue : nil
        if schedule.isArmed && !postSwitch { disarm("策略组已刷新，定时已停止。") }
        func report(_ message: String) {
            if let previousStatus = previousStatus {
                if self.status.stringValue == previousStatus { self.status.stringValue = previousStatus + " " + message }
            } else { self.status.stringValue = message }
        }
        invalidateGroups()
        groupRefreshInFlight = true
        let generation = groupGeneration, root = self.root
        updateControls()
        // Every failure, including a timeout, invalidates this generation. Never
        // leave a recurring authorization active with an unknown displayed group.
        func fail(_ message: String) {
            guard !self.closed, self.groupRefreshInFlight, self.groupGeneration == generation else { return }
            self.groupRefreshInFlight = false
            self.invalidateGroups()
            if postSwitch && self.schedule.isArmed {
                self.disarm()
                self.status.stringValue = message + " 为安全起见定时已停止，请刷新策略组后重新启用。"
            } else { report(message) }
            self.updateControls()
        }
        if postSwitch && schedule.isArmed && armedSwitch == nil {
            fail("定时策略组授权无效。")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(15)) {
            fail("策略组刷新超时。")
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let active = (try? ProfileRegistry.options(root: root))?.first(where: { $0.isCurrent })
            let detectedTun = ProfileRegistry.readTunEnabled(root: root)
            let profile = active.flatMap { current in
                preview.profiles.first { $0.option.id == current.id && multiBytesEqual($0.option.path, current.path) }
            }
            let snapshotMatches = profile.map { multiProfileSnapshotMatches(root: root, profile: $0) } ?? false
            let identity = snapshotMatches ? multiWaitForLocalController(root: root) : nil
            DispatchQueue.main.async {
                guard !self.closed, !self.busy, self.groupRefreshInFlight, self.groupGeneration == generation else { return }
                if let detectedTun = detectedTun { self.updateTunNoticeBanner(detectedTun) }
                guard active != nil else {
                    fail("无法读取 Clash Verge 当前订阅；请刷新配置。")
                    return
                }
                guard let profile = profile else {
                    self.groupRefreshInFlight = false
                    self.invalidateGroups()
                    self.status.stringValue = "当前订阅未勾选；跨订阅切换时会自动激活目标订阅。"
                    self.updateControls()
                    return
                }
                guard snapshotMatches else {
                    self.groupRefreshInFlight = false
                    self.invalidateGroups()
                    self.status.stringValue = "当前订阅内容已更新，正在重新读取节点…"
                    self.loadNodePreview()
                    return
                }
                guard let identity = identity else {
                    fail("无法连接 Mihomo 控制器；请确认 Clash Verge 正在运行。")
                    return
                }
                let controller = ClashController(settings: ControllerSettings(socket: identity.path, secret: ""))
                controller.eligibleGroupsPreservingNodeBytes(nodeNames: profile.names) { result in
                    guard !self.closed, !self.busy, self.groupRefreshInFlight, self.groupGeneration == generation else { return }
                    guard case .success(let groups) = result else { fail("读取策略组失败。"); return }
                    DispatchQueue.global(qos: .userInitiated).async {
                        let current = (try? ProfileRegistry.options(root: root))?.first(where: { $0.isCurrent })
                        let valid = current.map { $0.id == profile.option.id && multiBytesEqual($0.path, profile.option.path) } == true &&
                            multiProfileSnapshotMatches(root: root, profile: profile) && multiLocalController(root: root) == identity
                        DispatchQueue.main.async {
                            guard !self.closed, !self.busy, self.groupRefreshInFlight, self.groupGeneration == generation else { return }
                            guard valid else { fail("订阅或控制器已变化，请刷新策略组。"); return }
                            let candidates = multiGroupCandidates(groups, testedNames: profile.names)
                            let required = postSwitch && self.schedule.isArmed ? self.armedSwitch : nil
                            let choice = multiGroupRefreshChoice(previous: previous, recurring: required,
                                controller: identity, profile: profile, candidates: candidates)
                            if choice == .invalidateRecurringAuthorization {
                                fail("已授权的订阅、控制器或策略组已变化。")
                                return
                            }
                            self.groupContext = MultiGroupContext(controller: identity, profile: profile, groups: candidates)
                            for group in candidates { self.groupPopup.addItem(withTitle: "\(group.name)  [当前: \(group.now)]") }
                            if case .select(let index) = choice { self.groupPopup.selectItem(at: index + 1) }
                            self.groupRefreshInFlight = false
                            self.refreshActiveNodeVisuals()
                            let selectedTitle: String? = {
                                guard case .select(let index) = choice, candidates.indices.contains(index) else { return nil }
                                return candidates[index].name
                            }()
                            report(candidates.isEmpty ? "当前订阅没有可用的直接成员 Selector。" :
                                (selectedTitle != nil
                                    ? "策略组已自动选择 ‘\(selectedTitle!)’，对应当前订阅 ‘\(profile.option.name)’。"
                                    : "策略组已刷新，对应当前订阅 ‘\(profile.option.name)’；多组时请先选择。"))
                            self.updateControls()
#if !MULTI_UI_TEST
                            self.continuePendingSwitchIfNeeded()
#endif
                        }
                    }
                }
            }
        }
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        // Merely returning focus must not silently disable a recurring test,
        // block an activating click, or overwrite user feedback when unchanged.
#if !MULTI_UI_TEST
        reconnectRuntimeBridgeSilently()
#endif
        syncGroupsOnActivation()
    }

    private func syncGroupsOnActivation() {
        guard window != nil, !busy, !groupRefreshInFlight, !closed, !schedule.isArmed,
              let preview = selectionPreview else { return }
        let expectedGroupGen = groupGeneration
        let expectedPreviewGen = previewGeneration
        let hadGroupContext = (groupContext != nil)
        let statusAtStart = status.stringValue
        let root = self.root
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let active = (try? ProfileRegistry.options(root: root))?.first(where: { $0.isCurrent })
            let profile = active.flatMap { current in
                preview.profiles.first { $0.option.id == current.id && multiBytesEqual($0.option.path, current.path) }
            }
            let snapshotMatches = profile.map { multiProfileSnapshotMatches(root: root, profile: $0) } ?? false
            let identity = snapshotMatches ? multiLocalController(root: root) : nil
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.closed, !self.busy, !self.groupRefreshInFlight, !self.schedule.isArmed,
                      self.groupGeneration == expectedGroupGen, self.previewGeneration == expectedPreviewGen else { return }
                guard active != nil else {
                    if hadGroupContext {
                        self.invalidateGroups()
                        if self.status.stringValue == statusAtStart {
                            self.status.stringValue = "无法读取 Clash Verge 当前订阅；请刷新配置。"
                        }
                        self.updateControls()
                    }
                    return
                }
                guard let profile else {
                    if hadGroupContext {
                        self.invalidateGroups()
                        if self.status.stringValue == statusAtStart {
                            self.status.stringValue = "当前订阅未勾选；跨订阅切换时会自动激活目标订阅。"
                        }
                        self.updateControls()
                    }
                    return
                }
                guard snapshotMatches else {
                    self.invalidateGroups()
                    self.status.stringValue = "当前订阅内容已更新，正在重新读取节点…"
                    self.loadNodePreview()
                    return
                }
                guard let identity else {
                    if hadGroupContext {
                        self.invalidateGroups()
                        if self.status.stringValue == statusAtStart {
                            self.status.stringValue = "无法连接 Mihomo 控制器；请确认 Clash Verge 正在运行。"
                        }
                        self.updateControls()
                    }
                    return
                }
                let controller = ClashController(settings: ControllerSettings(socket: identity.path, secret: ""))
                controller.eligibleGroupsPreservingNodeBytes(nodeNames: profile.names) { [weak self] result in
                    guard let self, !self.closed, !self.busy, !self.groupRefreshInFlight, !self.schedule.isArmed,
                          self.groupGeneration == expectedGroupGen, self.previewGeneration == expectedPreviewGen else { return }
                    guard case .success(let groups) = result else {
                        if hadGroupContext {
                            self.invalidateGroups()
                            if self.status.stringValue == statusAtStart {
                                self.status.stringValue = "读取策略组失败。"
                            }
                            self.updateControls()
                        }
                        return
                    }
                    DispatchQueue.global(qos: .userInitiated).async {
                        let current = (try? ProfileRegistry.options(root: root))?.first(where: { $0.isCurrent })
                        let valid = current.map { $0.id == profile.option.id && multiBytesEqual($0.path, profile.option.path) } == true &&
                            multiProfileSnapshotMatches(root: root, profile: profile) && multiLocalController(root: root) == identity
                        DispatchQueue.main.async {
                            guard !self.closed, !self.busy, !self.groupRefreshInFlight, !self.schedule.isArmed,
                                  self.groupGeneration == expectedGroupGen, self.previewGeneration == expectedPreviewGen else { return }
                            guard valid else { return }
                            let candidates = multiGroupCandidates(groups, testedNames: profile.names)
                            if multiSameGroupContext(self.groupContext, controller: identity, profile: profile, candidates: candidates) {
                                return
                            }
                            let previous = self.selectedGroupCapture()
                            let choice = multiGroupRefreshChoice(previous: previous, recurring: nil,
                                                                 controller: identity, profile: profile, candidates: candidates)
                            self.groupPopup.removeAllItems()
                            self.groupPopup.addItem(withTitle: "请选择当前订阅策略组")
                            self.groupContext = MultiGroupContext(controller: identity, profile: profile, groups: candidates)
                            for group in candidates { self.groupPopup.addItem(withTitle: "\(group.name)  [当前: \(group.now)]") }
                            if case .select(let index) = choice { self.groupPopup.selectItem(at: index + 1) }
                            self.refreshActiveNodeVisuals()
                            if self.status.stringValue == statusAtStart {
                                let selectedTitle: String? = {
                                    guard case .select(let index) = choice, candidates.indices.contains(index) else { return nil }
                                    return candidates[index].name
                                }()
                                self.status.stringValue = candidates.isEmpty
                                    ? "当前订阅没有可用的直接成员 Selector。"
                                    : (selectedTitle != nil
                                        ? "策略组已自动选择 ‘\(selectedTitle!)’，对应当前订阅 ‘\(profile.option.name)’。"
                                        : "策略组已刷新，对应当前订阅 ‘\(profile.option.name)’；多组时请先选择。")
                            }
                            self.updateControls()
#if !MULTI_UI_TEST
                            self.continuePendingSwitchIfNeeded()
#endif
                        }
                    }
                }
            }
        }
    }

    @objc private func startLoadTest(_ sender: Any?) {
        window?.makeFirstResponder(nil)
        if viewMode == .history && (!historySelection.isEmpty || resultTable.selectedRowIndexes.count > 1) {
            let targets = selectedHistoryTargets()
            if !targets.isEmpty {
                launchHistoryBatch(targets, mode: .load20M)
                return
            }
        }
        guard !busy, !groupRefreshInFlight, !closed, !selected.isEmpty,
              selectionPreview != nil, !(nodeSelection?.isEmpty ?? true),
              let sizeIndex = sizeValues.firstIndex(of: 20 * 1_048_576) else { return }
        if viewMode == .history { setViewMode(.live, announce: false) }
        // A preset change must never preserve authorization for a recurring run.
        disarm(); pendingWinner = nil; pendingManual = nil; funnelStage = 0; funnelPromotedSelection = nil
        pendingRetestRestore = (nil, parallelBox.stringValue, modePopup.indexOfSelectedItem, sizePopup.indexOfSelectedItem)
        isApplyingPresetOverride = true
        parallelBox.stringValue = "2"; modePopup.selectItem(at: 1); sizePopup.selectItem(at: sizeIndex)
        isApplyingPresetOverride = false
        currentRunSource = .load20M
        updateControls()
        // Reuse the ordinary one-click flow; the visible preset is the user's action.
        startManual(loadTestButton)
    }

    private func buildProbeJobs(from batch: MultiPreparedBatch, targetIdentities: Set<MultiIdentity>) -> [BatchProbeProfileJob] {
        var jobs: [BatchProbeProfileJob] = []
        for profile in batch.profiles {
            let names = Set(profile.names.filter { targetIdentities.contains(MultiIdentity(profile: profile.option.id, node: $0)) })
            guard !names.isEmpty else { continue }
            jobs.append(BatchProbeProfileJob(
                profileIdentity: profile.option.id,
                yamlSnapshot: profile.data,
                allowedNodeNames: names,
                latencyTimeout: "2s",
                serverURL: nil
            ))
        }
        return jobs
    }

    @objc private func startInstantProbe(_ sender: Any?) {
        window?.makeFirstResponder(nil)
        guard !busy, !groupRefreshInFlight, !closed, !selected.isEmpty else { return }
        if viewMode == .history { setViewMode(.live, announce: false) }
        let selectedTargets = (nodeSelection?.isEmpty == false) ? nodeSelection! : multiDefaultNodeSelection(rows)
        launchInstantProbe(targetIdentities: selectedTargets)
    }

    private func launchInstantProbe(targetIdentities selectedTargets: Set<MultiIdentity>) {
        guard !busy, !groupRefreshInFlight, !closed, !selected.isEmpty,
              let batch = selectionPreview else { return }
        guard let executable = workerURL() else {
            status.stringValue = "测速组件缺失或不可执行，无法执行秒测延迟。"
            return
        }
        let probeJobs = buildProbeJobs(from: batch, targetIdentities: selectedTargets)
        guard !probeJobs.isEmpty else {
            status.stringValue = "没有可探测的节点，请先勾选节点。"
            return
        }
        cancelled = false
        probingActive = true
        busy = true
        funnelStage = 0
        funnelUsedStage0 = false
        probeTotalCount = selectedTargets.count
        probeDoneCount = 0
        probeAliveCount = 0
        for i in rows.indices {
            if selectedTargets.contains(rows[i].identity) {
                rows[i].probeAlive = nil
                rows[i].probeLatencyMs = nil
                rows[i].probeJitterMs = nil
                rows[i].probeHeadAttempts = nil
                rows[i].probeHeadSuccesses = nil
                rows[i].probeNodeType = nil
                if rows[i].measurement == nil { rows[i].state = "探活中" }
            }
        }
        reloadVisibleRows(preserving: highlightedIdentity())
        status.stringValue = "⚡ 正在 0 流量高并发秒测 \(probeTotalCount) 个节点的延迟与连通性…"
        startTestingMotionTimerIfNeeded()
        updateControls()
        let runner = MultiBatchProbeRunner(
            executable: executable,
            jobs: probeJobs,
            parallel: 24,
            onNode: { [weak self] profileID, outcome in
                guard let self, !self.closed, self.probingActive else { return }
                let ident = MultiIdentity(profile: profileID, node: outcome.nodeName)
                self.probeDoneCount += 1
                if outcome.alive { self.probeAliveCount += 1 }
                if let idx = self.rows.firstIndex(where: { $0.identity == ident }) {
                    self.rows[idx].probeLatencyMs = outcome.latencyMilliseconds
                    self.rows[idx].probeJitterMs = outcome.jitterMilliseconds
                    self.rows[idx].probeHeadAttempts = outcome.headAttempts
                    self.rows[idx].probeHeadSuccesses = outcome.headSuccesses
                    self.rows[idx].probeAlive = outcome.alive
                    self.rows[idx].probeNodeType = outcome.nodeType
                    self.rows[idx].testedAt = Date()
                    if self.rows[idx].measurement == nil {
                        self.rows[idx].state = outcome.alive ? "存活" : "不可用"
                    }
                    self.cacheRowTelemetry(self.rows[idx])
                    if let visRow = self.visibleRows.firstIndex(of: idx) {
                        self.resultTable.reloadData(forRowIndexes: IndexSet(integer: visRow),
                                                    columnIndexes: IndexSet(integersIn: 0..<self.resultTable.numberOfColumns))
                    }
                }
                self.status.stringValue = "⚡ 0流量秒扫：已完成 \(self.probeDoneCount)/\(self.probeTotalCount)（存活 \(self.probeAliveCount)）"
                self.updateDockAndProgressState()
                if outcome.alive && (self.probeAliveCount <= 3 || self.probeDoneCount % 6 == 0) {
                    self.updateChampionCard()
                }
            },
            onFinish: { [weak self] wasCancelled, hadFailure in
                guard let self, !self.closed else { return }
                let cancelledNow = wasCancelled || self.cancelled
                self.probeRunner = nil
                self.probingActive = false
                self.busy = false
                self.stopTestingMotionTimer()
                for i in self.rows.indices where self.rows[i].state == "探活中" {
                    self.rows[i].state = cancelledNow ? "已取消" : "不可用"
                    if !cancelledNow && self.rows[i].probeAlive == nil {
                        self.rows[i].probeAlive = false
                    }
                }
                self.clearSortColumn()
                let highlighted = self.highlightedIdentity()
                self.rows = multiRank(self.rows)
                self.reloadVisibleRows(preserving: highlighted)
                if cancelledNow {
                    self.status.stringValue = "⚡ 秒测延迟已停止（已扫 \(self.probeDoneCount)/\(self.probeTotalCount)，存活 \(self.probeAliveCount)）。"
                } else if hadFailure && self.probeDoneCount == 0 {
                    self.status.stringValue = "⚡ 秒测延迟未完成：测速组件异常或不支持 -batch-v1。"
                } else {
                    let aliveLats = self.rows.compactMap {
                        (selectedTargets.contains($0.identity) && $0.probeAlive == true) ? $0.probeLatencyMs : nil
                    }.sorted()
                    let latDetail: String
                    if let fastest = aliveLats.first {
                        let median = aliveLats[aliveLats.count / 2]
                        latDetail = String(format: " · 最快 %.0fms · 中位 %.0fms", fastest, median)
                    } else {
                        latDetail = ""
                    }
                    self.autopilotEventLog.append(TelemetryAutopilotEvent(
                        timestamp: Date().timeIntervalSince1970,
                        kind: "probe",
                        summary: "0流量秒测延迟：扫描 \(self.probeTotalCount) 节点，存活 \(self.probeAliveCount) 个\(latDetail)"
                    ))
                    self.status.stringValue = "⚡ 0流量秒扫完成：\(self.probeAliveCount)/\(self.probeTotalCount) 节点存活\(latDetail)（未消耗下载流量）。"
                }
                self.updateControls()
            }
        )
        probeRunner = runner
        runner.start()
    }

    @objc private func startFunnelTest(_ sender: Any?) {
        window?.makeFirstResponder(nil)
        if viewMode == .history && (!historySelection.isEmpty || resultTable.selectedRowIndexes.count > 1) {
            let targets = selectedHistoryTargets()
            if !targets.isEmpty {
                launchHistoryBatch(targets, mode: .funnel)
                return
            }
        }
        guard !busy, !groupRefreshInFlight, !closed, !selected.isEmpty,
              let preview = selectionPreview, let selection = nodeSelection, !selection.isEmpty,
              let quickIndex = sizeValues.firstIndex(of: 1 * 1_048_576) else { return }
        if viewMode == .history { setViewMode(.live, announce: false) }
        disarm(); pendingWinner = nil; pendingManual = nil
#if !MULTI_UI_TEST
        let preset = speedPreset
        let hidden = dedupEnabled ? currentDedup.hiddenIDs : []
        let scopedEligible = rows.filter {
            !hidden.contains($0.identity) && selection.contains($0.identity) && multiAutomaticNodeIsCandidate($0.nodeName)
        }
        let targetRows = scopedEligible.isEmpty
            ? rows.filter { !hidden.contains($0.identity) && selection.contains($0.identity) }
            : scopedEligible
        let stage0Targets = Set(targetRows.map(\.identity))
        guard !stage0Targets.isEmpty, let executable = workerURL() else { return }
        if stage0Targets.count > preset.stage1Limit {
            let probeJobs = buildProbeJobs(from: preview, targetIdentities: stage0Targets)
            if !probeJobs.isEmpty {
                cancelled = false
                probingActive = true
                busy = true
                funnelStage = -1
                funnelUsedStage0 = true
                funnelPromotedSelection = nil
                probeTotalCount = stage0Targets.count
                probeDoneCount = 0
                probeAliveCount = 0
                for i in rows.indices {
                    if stage0Targets.contains(rows[i].identity) {
                        rows[i].probeAlive = nil
                        rows[i].probeLatencyMs = nil
                        rows[i].probeJitterMs = nil
                        rows[i].probeHeadAttempts = nil
                        rows[i].probeHeadSuccesses = nil
                        rows[i].probeNodeType = nil
                        if rows[i].measurement == nil { rows[i].state = "探活中" }
                    }
                }
                reloadVisibleRows(preserving: highlightedIdentity())
                status.stringValue = "① 0流量秒扫 \(probeTotalCount) 个独立节点，筛出延迟最低前 \(preset.stage1Limit) 名进入 \(preset.steadySeconds) 秒稳态测速…"
                startTestingMotionTimerIfNeeded()
                updateControls()
                let runner = MultiBatchProbeRunner(
                    executable: executable,
                    jobs: probeJobs,
                    parallel: 24,
                    onNode: { [weak self] profileID, outcome in
                        guard let self, !self.closed, self.probingActive else { return }
                        let ident = MultiIdentity(profile: profileID, node: outcome.nodeName)
                        self.probeDoneCount += 1
                        if outcome.alive { self.probeAliveCount += 1 }
                        if let idx = self.rows.firstIndex(where: { $0.identity == ident }) {
                            self.rows[idx].probeLatencyMs = outcome.latencyMilliseconds
                            self.rows[idx].probeJitterMs = outcome.jitterMilliseconds
                            self.rows[idx].probeHeadAttempts = outcome.headAttempts
                            self.rows[idx].probeHeadSuccesses = outcome.headSuccesses
                            self.rows[idx].probeAlive = outcome.alive
                            self.rows[idx].probeNodeType = outcome.nodeType
                            self.rows[idx].testedAt = Date()
                            if self.rows[idx].measurement == nil {
                                self.rows[idx].state = outcome.alive ? "存活" : "不可用"
                            }
                            self.cacheRowTelemetry(self.rows[idx])
                            if let visRow = self.visibleRows.firstIndex(of: idx) {
                                self.resultTable.reloadData(forRowIndexes: IndexSet(integer: visRow),
                                                            columnIndexes: IndexSet(integersIn: 0..<self.resultTable.numberOfColumns))
                            }
                        }
                        self.status.stringValue = "① 0流量秒扫：\(self.probeDoneCount)/\(self.probeTotalCount)（存活 \(self.probeAliveCount)）"
                        self.updateDockAndProgressState()
                    },
                    onFinish: { [weak self] wasCancelled, hadFailure in
                        guard let self, !self.closed else { return }
                        self.probeRunner = nil
                        self.probingActive = false
                        self.busy = false
                        self.stopTestingMotionTimer()
                        if wasCancelled || self.cancelled {
                            self.funnelStage = 0; self.funnelUsedStage0 = false; self.funnelPromotedSelection = nil
                            for i in self.rows.indices where self.rows[i].state == "探活中" { self.rows[i].state = "已取消" }
                            self.reloadVisibleRows(preserving: self.highlightedIdentity())
                            self.status.stringValue = "优选已在秒扫阶段停止。"
                            self.updateControls()
                            return
                        }
                        for i in self.rows.indices where self.rows[i].state == "探活中" {
                            self.rows[i].probeAlive = false
                            self.rows[i].state = "不可用"
                        }
                        let aliveSorted = self.rows
                            .filter { stage0Targets.contains($0.identity) && $0.probeAlive == true && $0.probeLatencyMs != nil }
                            .sorted { a, b in
                                let la = a.probeLatencyMs ?? Double.infinity
                                let lb = b.probeLatencyMs ?? Double.infinity
                                return la == lb ? a.index < b.index : la < lb
                            }
                        if aliveSorted.isEmpty {
                            if hadFailure {
                                self.launchSteadyBatchSpeed(targetIdentities: stage0Targets, preset: preset, stage: 1, switching: self.autoSwitch.state == .on)
                            } else {
                                self.funnelStage = 0; self.funnelUsedStage0 = false; self.funnelPromotedSelection = nil
                                self.rows = multiRank(self.rows)
                                self.reloadVisibleRows(preserving: self.highlightedIdentity())
                                self.status.stringValue = "① 0流量秒扫未发现存活节点，已跳过下载测速（0 流量消耗）。"
                                self.updateControls()
                            }
                            return
                        }
                        let promoted = Set(aliveSorted.prefix(preset.stage1Limit).map(\.identity))
                        self.funnelPromotedSelection = promoted
                        self.launchSteadyBatchSpeed(targetIdentities: promoted, preset: preset, stage: 1, switching: self.autoSwitch.state == .on)
                    }
                )
                probeRunner = runner
                runner.start()
                return
            }
        }
        funnelUsedStage0 = false
        launchSteadyBatchSpeed(targetIdentities: stage0Targets, preset: preset, stage: 1, switching: autoSwitch.state == .on)
        return
#else
        isApplyingPresetOverride = true
        parallelBox.stringValue = "6"; modePopup.selectItem(at: 0); sizePopup.selectItem(at: quickIndex)
        isApplyingPresetOverride = false
        funnelStage = 1; funnelUsedStage0 = false; funnelPromotedSelection = nil
        currentRunSource = .funnelStage1
        updateControls()
        startManual(funnelButton)
#endif
    }

#if !MULTI_UI_TEST
    private func launchSteadyBatchSpeed(targetIdentities: Set<MultiIdentity>,
                                        preset: MultiSpeedPreset,
                                        stage: Int,
                                        switching: Bool) {
        guard !busy, !groupRefreshInFlight, !closed,
              let preview = selectionPreview,
              let executable = workerURL(),
              let token = schedule.beginManualRun() else { return }
        let isStage2 = (stage == 2)
        let parallel = isStage2 ? 1 : preset.parallel
        let durationSec = isStage2 ? 4 : preset.steadySeconds
        let capBytes = isStage2 ? max(32 * 1_048_576, preset.downloadCapBytes) : preset.downloadCapBytes
        let streams = isStage2 ? 4 : preset.streams
        let opts = MultiBatchOptions(
            downloadBytes: capBytes,
            streams: streams,
            latencyTimeout: "3s",
            downloadTimeout: "3s",
            serverURL: nil,
            maxDurationSeconds: durationSec
        )
        let jobs: [BatchSpeedProfileJob] = preview.profiles.compactMap { profile in
            let names = Set(profile.names.filter { targetIdentities.contains(MultiIdentity(profile: profile.option.id, node: $0)) })
            guard !names.isEmpty else { return nil }
            return BatchSpeedProfileJob(profileIdentity: profile.option.id, yamlSnapshot: profile.data, allowedNodeNames: names, options: opts)
        }
        guard !jobs.isEmpty else {
            _ = schedule.finishRun(token, now: TestSchedule.monotonicNow())
            return
        }
        activeRunKind = .normal
        currentRunSource = isStage2 ? .funnelStage2 : .funnelStage1
        funnelStage = stage
        cancelled = false; runFailure = false; runScheduled = false; runCapture = nil
        pendingWinner = nil; pendingManual = nil; manualSwitchDisarmedSchedule = false
        activeToken = token
        runSwitchRequested = switching
        requestedSwitchCapture = switching ? selectedGroupCapture() : nil
        busy = true
        speedBatchActive = true
        currentBatch = preview
        liveProgressByIdentity.removeAll()
        liveSpeedSamples.removeAll()
        completedSpeedSamples.removeAll()
        lastLiveStatusUpdateAt = 0
        testingMotionPhase = 0
        runIdentities = targetIdentities
        for i in rows.indices {
            if targetIdentities.contains(rows[i].identity) {
                if isStage2, let s1 = rows[i].eligibleScore { rows[i].stage1Score = s1 }
                rows[i].measurement = nil
                rows[i].state = "等待"
            }
        }
        reloadVisibleRows(preserving: highlightedIdentity())
        let stageLabel = isStage2 ? "独占复核前 \(targetIdentities.count) 名" : "稳态测速前 \(targetIdentities.count) 名"
        status.stringValue = "⚡ 正在\(stageLabel)（每节点 \(durationSec) 秒稳态采样，自动丢弃前 1 秒慢启动）…"
        startTestingMotionTimerIfNeeded()
        updateControls()

        let batchRunner = MultiBatchSpeedRunner(
            executable: executable,
            jobs: jobs,
            parallel: parallel,
            onProgress: { [weak self] profileID, nodeName, progress in
                guard let self, !self.closed, self.busy, self.activeToken == token else { return }
                let identity = MultiIdentity(profile: profileID, node: nodeName)
                guard self.runIdentities.contains(identity) else { return }
                let now = ProcessInfo.processInfo.systemUptime
                self.liveProgressByIdentity[identity] = MultiLiveProgress(
                    phase: progress.phase,
                    receivedBytes: progress.receivedBytes,
                    expectedBytes: progress.expectedBytes,
                    bytesPerSecond: progress.bytesPerSecond,
                    updatedAt: now
                )
                if progress.phase == .download && progress.bytesPerSecond > 0 {
                    var samples = self.liveSpeedSamples[identity] ?? []
                    samples.append(CGFloat(progress.bytesPerSecond / 1_048_576))
                    if samples.count > 24 { samples.removeFirst(samples.count - 24) }
                    self.liveSpeedSamples[identity] = samples
                }
                self.updateVisibleTestingCells()
                self.updateDockAndProgressState()
                self.updateChampionCard()
                if now - self.lastLiveStatusUpdateAt >= 0.15 {
                    self.updateLiveStatusText()
                }
            },
            onNode: { [weak self] profileID, measurement in
                guard let self, !self.closed, self.activeToken == token else { return }
                let identity = MultiIdentity(profile: profileID, node: measurement.nodeName)
                guard let index = self.rows.firstIndex(where: { $0.identity == identity }) else { return }
                self.liveProgressByIdentity.removeValue(forKey: identity)
                if let samples = self.liveSpeedSamples.removeValue(forKey: identity), samples.count >= 2 {
                    self.completedSpeedSamples[identity] = samples
                }
                self.rows[index].measurement = measurement
                self.rows[index].testedAt = Date()
                if measurement.score == nil {
                    self.rows[index].state = VerifiedMeasurement.humanFailureLabel(
                        for: measurement.failReason,
                        headSuccesses: measurement.headSuccesses,
                        receivedBytes: measurement.receivedBytes
                    )
                } else if self.rows[index].eligibleScore == nil {
                    self.rows[index].state = "信息项（不参与排名）"
                } else {
                    self.rows[index].state = "有效"
                }
                self.cacheRowTelemetry(self.rows[index])
                if multiAutomaticNodeIsCandidate(measurement.nodeName),
                   let option = preview.profiles.first(where: { $0.option.id == profileID })?.option
                       ?? self.registry.first(where: { $0.id == profileID }) {
                    let record = TelemetrySampleRecord(
                        timestamp: Date().timeIntervalSince1970,
                        profileUID: option.uid,
                        profileName: option.name,
                        nodeName: measurement.nodeName,
                        nodeType: measurement.nodeType,
                        source: self.currentRunSource,
                        requestedBytes: max(measurement.receivedBytes, 262_144),
                        streams: streams,
                        downloadComplete: measurement.downloadComplete,
                        downloadBytesPerSecond: measurement.downloadBytesPerSecond,
                        latencyMilliseconds: measurement.latencyMilliseconds,
                        jitterMilliseconds: measurement.jitterMilliseconds,
                        headAttempts: measurement.headAttempts,
                        headSuccesses: measurement.headSuccesses,
                        compositeScore: self.rows[index].eligibleScore
                    )
                    self.telemetryStore.recordSampleAsync(record)
                }
                self.reloadVisibleRows(preserving: self.highlightedIdentity())
                let done = self.rows.filter { self.runIdentities.contains($0.identity) && $0.state != "等待" }.count
                self.status.stringValue = "\(stageLabel)：已完成 \(done) / \(self.runIdentities.count)…"
                self.updateDockAndProgressState()
                self.updateChampionCard()
            },
            onFinish: { [weak self] wasCancelled, hadFailure in
                guard let self, !self.closed, self.activeToken == token else { return }
                self.speedBatchRunner = nil
                self.speedBatchActive = false
                self.liveProgressByIdentity.removeAll()
                self.liveSpeedSamples.removeAll()
                self.stopTestingMotionTimer()
                let cancelledNow = wasCancelled || self.cancelled
                if cancelledNow {
                    for i in self.rows.indices where self.rows[i].state == "等待" { self.rows[i].state = "已取消" }
                    self.clearSortColumn()
                    self.rows = multiRank(self.rows)
                    self.reloadVisibleRows(preserving: self.highlightedIdentity())
                    self.abort(token, "测速已停止；已完成的结果已保留。")
                    return
                }
                for i in self.rows.indices where self.rows[i].state == "等待" {
                    self.rows[i].state = "连不上"
                }
                self.clearSortColumn()
                self.rows = multiRank(self.rows)
                self.reloadVisibleRows(preserving: self.highlightedIdentity())
                if self.viewMode == .history { self.refreshHistoryLeaderboard() }

                let winners = self.rows.filter { self.runIdentities.contains($0.identity) && $0.eligibleScore != nil }
                if stage == 1 && preset.confirmsTop3Exclusive && winners.count >= 2 {
                    let top3 = Set(winners.prefix(3).map(\.identity))
                    self.funnelPromotedSelection = top3
                    _ = self.schedule.finishRun(token, now: TestSchedule.monotonicNow())
                    self.activeToken = nil; self.busy = false; self.currentBatch = nil
                    self.launchSteadyBatchSpeed(targetIdentities: top3, preset: preset, stage: 2, switching: switching)
                    return
                }
                guard let winner = winners.first, let measurement = winner.measurement,
                      let profile = preview.profiles.first(where: { $0.option.id == winner.identity.profile }) else {
                    self.abort(token, hadFailure ? "测速组件异常，未产出有效节点。" : "本轮未测出可用下载节点，请展开明细查看各节点失败原因。")
                    return
                }
                let spdText = String(format: "%.2f MiB/s", measurement.downloadBytesPerSecond / 1_048_576)
                guard switching, !self.switchOutcomeUnknown else {
                    self.abort(token, "✓ 优选完成：最快「\(multiDisplayNodeName(winner.nodeName))」（\(spdText) · \(Int(round(measurement.latencyMilliseconds))) ms）；自动切换已关，可一键点击切换。")
                    return
                }
                let pending = MultiPendingWinner(profile: profile, node: winner.nodeName, measurement: measurement)
                if preview.registry.first(where: { $0.isCurrent })?.id != profile.option.id {
                    self.pendingWinner = pending
                    self.abort(token, "最优节点「\(multiDisplayNodeName(winner.nodeName))」位于「\(profile.option.name)」，正在热切换订阅并应用…")
                    self.continuePendingSwitchIfNeeded()
                } else if let capture = self.selectedGroupCapture() {
                    self.preflight(preview, authorized: capture, token: token, scheduled: false) { fresh in
                        guard self.activeToken == token else { return }
                        guard let fresh else {
                            self.abort(token, "优选完成：最快「\(multiDisplayNodeName(winner.nodeName))」（\(spdText)）；策略组状态已变化，请手动点「切换」。")
                            return
                        }
                        self.applyCurrentWinner(pending, batch: preview, capture: fresh, token: token)
                    }
                } else {
                    self.abort(token, "✓ 优选完成：最快「\(multiDisplayNodeName(winner.nodeName))」（\(spdText)）；请先选好策略组后点「切换」。")
                }
            }
        )
        speedBatchRunner = batchRunner
        batchRunner.start()
    }
#endif

    private func startFunnelStage1WithOverride(_ overrideSelection: Set<MultiIdentity>) {
        guard !busy, !groupRefreshInFlight, !closed, let token = schedule.beginManualRun() else { return }
        activeRunKind = .normal
        cancelled = false; runFailure = false; runScheduled = false; runCapture = nil
        pendingWinner = nil; pendingManual = nil; manualSwitchDisarmedSchedule = false; activeToken = token
        let switching = autoSwitch.state == .on
        requestedSwitchCapture = switching ? selectedGroupCapture() : nil
        prepare(nodeSelection: overrideSelection,
                statusMessage: "① 秒扫完成（存活 \(probeAliveCount)），前 \(overrideSelection.count) 低延迟节点进入 ② 1MiB 海选…") { [weak self] batch in
            guard let self = self, !self.closed else { return }
            guard self.allowed(token, scheduled: false), let batch = batch, self.describe(batch) != nil,
                  !switching || !self.switchOutcomeUnknown else {
                self.funnelStage = 0; self.funnelUsedStage0 = false; self.funnelPromotedSelection = nil
                self.disarm(); self.abort(token, "已停止或订阅无效、已变化、超出预算；定时已停止。")
                return
            }
            guard self.allowed(token, scheduled: false),
                  !switching || !multiBatchIncludesCurrent(batch) || self.requestedSwitchCapture != nil else {
                self.funnelStage = 0; self.funnelUsedStage0 = false; self.funnelPromotedSelection = nil
                self.disarm(); self.abort(token, "请先在主界面选择当前订阅的策略组；未开始测速。"); return
            }
            self.verifyAndLaunch(batch, token: token, scheduled: false, switching: switching)
        }
    }

    private func heroOrHighlightedRow() -> MultiRow? {
        let scoped = activeScopeRows()
        let bestScored = multiRank(scoped).first { $0.eligibleScore != nil }
        let highlighted: MultiRow? = (showFullNodeTable && visibleRows.indices.contains(resultTable.selectedRow))
            ? rows[visibleRows[resultTable.selectedRow]] : nil
        let bestProbed: MultiRow? = scoped.filter {
            $0.probeAlive == true && $0.probeLatencyMs != nil && multiAutomaticNodeIsCandidate($0.nodeName)
        }.min { ($0.probeLatencyMs ?? .infinity) < ($1.probeLatencyMs ?? .infinity) }
        let activeNodeRow: MultiRow? = activeClashNodeIdentity().flatMap { aid in rows.first(where: { $0.identity == aid }) }
        return bestScored ?? highlighted ?? bestProbed ?? activeNodeRow
    }

    @objc private func switchChampionRoute(_ sender: Any?) {
        guard !busy, !groupRefreshInFlight, !closed, !switchOutcomeUnknown else { return }
        if viewMode == .history {
            guard let summary = heroHistorySummary() else { return }
            switchHistorySummary(summary)
            return
        }
        guard let batch = selectionPreview, let hero = heroOrHighlightedRow(),
              let profile = batch.profiles.first(where: { $0.option.id == hero.identity.profile }),
              hero.identity == MultiIdentity(profile: profile.option.id, node: hero.nodeName),
              profile.names.contains(where: { multiBytesEqual($0, hero.nodeName) }) else { return }
        manualSwitchDisarmedSchedule = false
        beginManualSwitch(MultiPickerChoice(profile: profile, node: hero.nodeName))
    }

    @objc private func retestChampionRoute(_ sender: Any?) {
        guard !busy, !groupRefreshInFlight, !closed else { return }
        if viewMode == .history {
            guard let summary = heroHistorySummary() else { return }
            retestHistorySummary(summary)
            return
        }
        guard selectionPreview != nil,
              let hero = heroOrHighlightedRow(),
              let sizeIndex = sizeValues.firstIndex(of: 20 * 1_048_576) else { return }
        disarm(); pendingWinner = nil; pendingManual = nil; funnelStage = 0; funnelPromotedSelection = nil
        pendingRetestRestore = (nodeSelection, parallelBox.stringValue, modePopup.indexOfSelectedItem, sizePopup.indexOfSelectedItem)
        nodeSelection = [hero.identity]
        parallelBox.stringValue = "1"; modePopup.selectItem(at: 1); sizePopup.selectItem(at: sizeIndex)
        currentRunSource = .retest
        reloadVisibleRows(preserving: hero.identity); updateControls()
        startManual(champRetestButton)
    }

    @objc private func doubleClickResultRow(_ sender: Any?) {
        let clicked = resultTable.clickedRow
        let valid = (viewMode == .history) ? historyVisibleIndices.indices.contains(clicked) : visibleRows.indices.contains(clicked)
        guard clicked >= 0, valid else { return }
        resultTable.selectRowIndexes(IndexSet(integer: clicked), byExtendingSelection: false)
        switchSelectedResult(sender)
    }

    @objc private func contextSwitchRow(_ sender: Any?) {
        let targetRow = resultTable.clickedRow >= 0 ? resultTable.clickedRow : resultTable.selectedRow
        let valid = (viewMode == .history) ? historyVisibleIndices.indices.contains(targetRow) : visibleRows.indices.contains(targetRow)
        guard targetRow >= 0, valid else { return }
        resultTable.selectRowIndexes(IndexSet(integer: targetRow), byExtendingSelection: false)
        switchSelectedResult(sender)
    }

    @objc private func contextRetestRow(_ sender: Any?) {
        let targetRow = resultTable.clickedRow >= 0 ? resultTable.clickedRow : resultTable.selectedRow
        guard !busy, !groupRefreshInFlight, !closed, targetRow >= 0 else { return }
        if viewMode == .history {
            let targets = selectedHistoryTargets(preferredRow: targetRow)
            guard !targets.isEmpty else { return }
            if targets.count == 1 {
                retestHistorySummary(targets[0])
            } else {
                launchHistoryBatch(targets, mode: .load20M)
            }
            return
        }
        guard selectionPreview != nil, visibleRows.indices.contains(targetRow),
              let sizeIndex = sizeValues.firstIndex(of: 20 * 1_048_576) else { return }
        let row = rows[visibleRows[targetRow]]
        disarm(); pendingWinner = nil; pendingManual = nil; funnelStage = 0; funnelPromotedSelection = nil
        pendingRetestRestore = (nodeSelection, parallelBox.stringValue, modePopup.indexOfSelectedItem, sizePopup.indexOfSelectedItem)
        nodeSelection = [row.identity]
        parallelBox.stringValue = "1"; modePopup.selectItem(at: 1); sizePopup.selectItem(at: sizeIndex)
        currentRunSource = .retest
        reloadVisibleRows(preserving: row.identity); updateControls()
        startManual(champRetestButton)
    }

    @objc private func contextCheckOnlyRow(_ sender: Any?) {
        let targetRow = resultTable.clickedRow >= 0 ? resultTable.clickedRow : resultTable.selectedRow
        if viewMode == .history {
            guard !busy, historyVisibleIndices.indices.contains(targetRow) else { return }
            let s = historySummaries[historyVisibleIndices[targetRow]]
            historySelection = [s.identity]
            let checkCol = resultTable.column(withIdentifier: NSUserInterfaceItemIdentifier("check"))
            if checkCol >= 0 && resultTable.numberOfRows > 0 {
                resultTable.reloadData(forRowIndexes: IndexSet(integersIn: 0..<resultTable.numberOfRows), columnIndexes: IndexSet(integer: checkCol))
            }
            updateControls()
            status.stringValue = "长效优选榜已仅勾选节点：\(s.nodeName)"
            return
        }
        guard !busy, viewMode == .live, nodeSelection != nil,
              visibleRows.indices.contains(targetRow), rows.indices.contains(visibleRows[targetRow]) else { return }
        let row = rows[visibleRows[targetRow]]
        nodeSelection = [row.identity]
        pendingWinner = nil; pendingManual = nil; manualSwitchDisarmedSchedule = false
        disarm("节点勾选已变化，定时已停止。")
        reloadVisibleRows(preserving: row.identity)
        updateControls()
        status.stringValue = "已仅勾选节点：\(row.nodeName)"
    }

    @objc private func contextProbeRow(_ sender: Any?) {
        let targetRow = resultTable.clickedRow >= 0 ? resultTable.clickedRow : resultTable.selectedRow
        guard !busy, !groupRefreshInFlight, !closed, viewMode == .live,
              visibleRows.indices.contains(targetRow), rows.indices.contains(visibleRows[targetRow]) else { return }
        let row = rows[visibleRows[targetRow]]
        launchInstantProbe(targetIdentities: [row.identity])
    }

    @objc private func contextFilterSameProfile(_ sender: Any?) {
        let targetRow = resultTable.clickedRow >= 0 ? resultTable.clickedRow : resultTable.selectedRow
        guard !busy, viewMode == .live,
              visibleRows.indices.contains(targetRow), rows.indices.contains(visibleRows[targetRow]) else { return }
        let row = rows[visibleRows[targetRow]]
        let compactSub = compactProfileName(forProfileID: row.identity.profile, fallbackName: row.profileName)
        let searchQuery: String
        if let opt = registry.first(where: { $0.id == row.identity.profile }) {
            let dupCount = registry.filter { $0.name == opt.name }.count
            searchQuery = dupCount > 1 ? "\(opt.name) \(String(opt.uid.prefix(4)))" : opt.name
        } else {
            searchQuery = row.profileName
        }
        nodeSearch.stringValue = searchQuery
        reloadVisibleRows()
        updateControls()
        status.stringValue = "已筛选订阅：\(compactSub)（共 \(visibleRows.count) 个节点）"
    }

    @objc private func contextFilterSameRegion(_ sender: Any?) {
        let targetRow = resultTable.clickedRow >= 0 ? resultTable.clickedRow : resultTable.selectedRow
        guard !busy, targetRow >= 0 else { return }
        if viewMode == .history {
            guard historyVisibleIndices.indices.contains(targetRow) else { return }
            let region = telemetryClassifyNodeRegion(historySummaries[historyVisibleIndices[targetRow]].nodeName)
            guard region != .other else { return }
            historyRegionFilter = region
            reloadVisibleHistoryRows()
            updateControls()
            status.stringValue = "已筛选长效优选地区：\(region.chipTitle)（共 \(historyVisibleIndices.count) 个候选）"
            return
        }
        guard visibleRows.indices.contains(targetRow), rows.indices.contains(visibleRows[targetRow]) else { return }
        let region = rows[visibleRows[targetRow]].region
        guard region != .other else { return }
        activeRegionFilter = region
        reloadVisibleRows()
        updateControls()
        status.stringValue = "已筛选地区：\(region.chipTitle)（共 \(visibleRows.count) 个节点）"
    }

    @objc private func contextJumpToLiveRow(_ sender: Any?) {
        let targetRow = resultTable.clickedRow >= 0 ? resultTable.clickedRow : resultTable.selectedRow
        guard !busy, viewMode == .history, historyVisibleIndices.indices.contains(targetRow) else { return }
        let targets = selectedHistoryTargets(preferredRow: targetRow)
        if targets.count > 1 {
            launchHistoryBatch(targets, mode: .syncOnly)
            return
        }
        let summary = historySummaries[historyVisibleIndices[targetRow]]
        let targetID = MultiIdentity(profile: summary.identity.profile, node: summary.nodeName)
        if !rows.contains(where: { $0.identity == targetID }) {
            launchHistoryBatch([summary], mode: .syncOnly)
            return
        }
        nodeSearch.stringValue = ""
        statusFilter = .all
        setViewMode(.live, announce: false)
        reloadVisibleRows(preserving: targetID)
        if let visIdx = visibleRows.firstIndex(where: { rows[$0].identity == targetID }) {
            resultTable.selectRowIndexes(IndexSet(integer: visIdx), byExtendingSelection: false)
            resultTable.scrollRowToVisible(visIdx)
        }
        status.stringValue = "已在实时队列中定位：\(summary.nodeName)"
        updateControls()
    }

    @objc private func contextCopyNodeName(_ sender: Any?) {
        let targetRow = resultTable.clickedRow >= 0 ? resultTable.clickedRow : resultTable.selectedRow
        guard targetRow >= 0 else { return }
        let name: String
        if viewMode == .history {
            let targets = selectedHistoryTargets(preferredRow: targetRow)
            guard !targets.isEmpty else { return }
            let joined = targets.map(\.nodeName).joined(separator: "\n")
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(joined, forType: .string)
            status.stringValue = targets.count == 1 ? "已复制节点名称：\(targets[0].nodeName)" : "已复制 \(targets.count) 个长效节点名称。"
            return
        } else {
            guard visibleRows.indices.contains(targetRow) else { return }
            name = rows[visibleRows[targetRow]].nodeName
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(name, forType: .string)
        status.stringValue = "已复制节点名称：\(name)"
    }

    @objc private func contextCopyRowSummary(_ sender: Any?) {
        let targetRow = resultTable.clickedRow >= 0 ? resultTable.clickedRow : resultTable.selectedRow
        guard targetRow >= 0 else { return }
        let summaryLine: String
        if viewMode == .history {
            let targets = selectedHistoryTargets(preferredRow: targetRow)
            guard !targets.isEmpty else { return }
            let lines = targets.map { s -> String in
                let speed = s.successCount > 0 ? String(format: "%.2f MiB/s", s.weightedMedianSpeedBytesPerSecond / 1_048_576) : "—"
                let lat = s.successCount > 0 ? String(format: "%.1f ms", s.weightedMedianLatencyMs) : "—"
                return String(format: "[%@] %@ · 吞吐 %@ · 延迟 %@ · 可用 %.0f%% · 长效分 %.1f",
                              displayProfileName(for: s), s.nodeName, speed, lat, s.availabilityRate * 100, s.longTermScore)
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
            status.stringValue = targets.count == 1 ? "已复制节点测速摘要。" : "已复制 \(targets.count) 个长效节点摘要。"
            return
        } else {
            guard visibleRows.indices.contains(targetRow), rows.indices.contains(visibleRows[targetRow]) else { return }
            let row = rows[visibleRows[targetRow]]
            if let m = row.measurement {
                let failures = m.headAttempts > 0 ? 100.0 * Double(m.headAttempts - m.headSuccesses) / Double(m.headAttempts) : 100
                let scoreStr = row.eligibleScore.map { String(format: "%.2f", $0) } ?? row.state
                summaryLine = String(format: "[%@] %@ (%@) · %.2f MiB/s · 延迟 %.1f ms · 抖动 %.1f ms · 丢包 %.1f%% · 评分 %@",
                                     row.profileName, row.nodeName, m.nodeType.uppercased(),
                                     m.downloadBytesPerSecond / 1_048_576, m.latencyMilliseconds, m.jitterMilliseconds, failures, scoreStr)
            } else {
                summaryLine = "[\(row.profileName)] \(row.nodeName) · \(row.state)"
            }
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(summaryLine, forType: .string)
        status.stringValue = "已复制节点测速摘要。"
    }

    @objc private func undoLastSwitch(_ sender: Any?) {
        guard !busy, !groupRefreshInFlight, !closed, !switchOutcomeUnknown,
              let undoChoice = lastUndoSwitchChoice else { return }
        manualSwitchDisarmedSchedule = false
        beginManualSwitch(undoChoice)
    }

    @objc private func switchSelectedResult(_ sender: Any?) {
        guard !busy, !groupRefreshInFlight, !closed, !switchOutcomeUnknown else { return }
        if viewMode == .history {
            guard historyVisibleIndices.indices.contains(resultTable.selectedRow) else { return }
            switchHistorySummary(historySummaries[historyVisibleIndices[resultTable.selectedRow]])
            return
        }
        guard let batch = selectionPreview,
              visibleRows.indices.contains(resultTable.selectedRow) else { return }
        let row = rows[visibleRows[resultTable.selectedRow]]
        guard let profile = batch.profiles.first(where: { $0.option.id == row.identity.profile }),
              row.identity == MultiIdentity(profile: profile.option.id, node: row.nodeName),
              profile.names.contains(where: { multiBytesEqual($0, row.nodeName) }) else { return }
        manualSwitchDisarmedSchedule = false
        beginManualSwitch(MultiPickerChoice(profile: profile, node: row.nodeName))
    }

    private func allowed(_ token: TestSchedule.RunToken?, scheduled: Bool) -> Bool {
        let isArmed = (activeRunKind == .patrol) ? patrolSchedule.isArmed : schedule.isArmed
        return multiRunPermitted(closed: closed, cancelled: cancelled, tokenMatches: token == nil || activeToken == token,
                                 scheduled: scheduled, armed: isArmed)
    }

    // Freshly discover the unique same-user socket and revalidate profile bytes
    // on both sides of the controller GET. For a recurring run, authorization
    // fixes the profile, socket and group but *not* the old `now`: it is fetched
    // afresh for each run. No modal is shown on timer ticks.
    private func preflight(_ batch: MultiPreparedBatch, authorized: MultiSwitchCapture?,
                           token: TestSchedule.RunToken?, scheduled: Bool,
                           completion: @escaping (MultiSwitchCapture?) -> Void) {
        guard allowed(token, scheduled: scheduled), !switchOutcomeUnknown, let prior = authorized,
              let active = batch.registry.first(where: { $0.isCurrent }),
              let profile = batch.profiles.first(where: { $0.option.id == active.id }) else { completion(nil); return }
        let root = self.root
        status.stringValue = funnelStage == 2 ? "初筛完成，正在确认二阶段 20MiB 加压决选的当前订阅和 Selector…" : "正在确认当前订阅和本地 Selector…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let valid = (try? multiRevalidate(root: root, batch: batch)) != nil
            let identity = valid ? multiWaitForLocalController(root: root) : nil
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.allowed(token, scheduled: scheduled), let identity = identity else { completion(nil); return }
                guard identity == prior.controller, profile.option.id == prior.profile.option.id,
                      multiBytesEqual(profile.option.path, prior.profile.option.path), profile.data == prior.profile.data,
                      profile.version == prior.profile.version else { completion(nil); return }
                let isStage2 = self.funnelStage == 2
                let queryNames = isStage2 ? prior.profile.names : profile.names
                let captureProfile = isStage2 ? prior.profile : profile
                let controller = ClashController(settings: ControllerSettings(socket: identity.path, secret: ""))
                controller.eligibleGroupsPreservingNodeBytes(nodeNames: queryNames) { result in
                    guard self.allowed(token, scheduled: scheduled), case .success(let groups) = result else { completion(nil); return }
                    DispatchQueue.global(qos: .userInitiated).async {
                        let stillValid = (try? multiRevalidate(root: root, batch: batch)) != nil && multiLocalController(root: root) == identity
                        DispatchQueue.main.async {
                            guard self.allowed(token, scheduled: scheduled), stillValid else { completion(nil); return }
                            let candidates = multiGroupCandidates(groups, testedNames: queryNames)
                            let matches = candidates.filter { multiBytesEqual($0.name, prior.groupName) }
                            guard self.allowed(token, scheduled: scheduled), matches.count == 1,
                                  scheduled || multiBytesEqual(matches[0].now, prior.now) else { completion(nil); return }
                            let group = matches[0]
                            completion(MultiSwitchCapture(controller: identity, profile: captureProfile, groupName: group.name, now: group.now))
                        }
                    }
                }
            }
        }
    }

    @objc private func startManual(_ sender: Any?) {
        window?.makeFirstResponder(nil)
        if viewMode == .history && (sender as AnyObject?) !== champRetestButton && (!historySelection.isEmpty || resultTable.selectedRowIndexes.count > 1) {
            let targets = selectedHistoryTargets()
            if !targets.isEmpty {
                launchHistoryBatch(targets, mode: .standard)
                return
            }
        }
        guard !busy, !groupRefreshInFlight, !closed, let token = schedule.beginManualRun() else { return }
        if viewMode == .history { setViewMode(.live, announce: false) }
        if (sender as AnyObject?) !== funnelButton { funnelStage = 0; funnelPromotedSelection = nil }
        if (sender as AnyObject?) === funnelButton {
            currentRunSource = .funnelStage1
        } else if (sender as AnyObject?) === loadTestButton {
            currentRunSource = .load20M
        } else if (sender as AnyObject?) === champRetestButton {
            currentRunSource = .retest
        } else {
            currentRunSource = .manual
        }
        activeRunKind = .normal
        cancelled = false; runFailure = false; runScheduled = false; runCapture = nil
        pendingWinner = nil; pendingManual = nil; manualSwitchDisarmedSchedule = false; activeToken = token
        let switching = autoSwitch.state == .on
        requestedSwitchCapture = switching ? selectedGroupCapture() : nil
        prepare { [weak self] batch in
            guard let self = self, !self.closed else { return }
            guard self.allowed(token, scheduled: false), let batch = batch, self.describe(batch) != nil,
                  !switching || !self.switchOutcomeUnknown else {
                self.disarm(); self.abort(token, "已停止或订阅无效、已变化、超出预算；定时已停止。")
                return
            }
            if let armed = self.armedBatch, !multiSameSnapshots(armed, batch) {
                self.disarm("订阅内容已变化，定时已停止。")
            }
            guard self.allowed(token, scheduled: false),
                  !switching || !multiBatchIncludesCurrent(batch) || self.requestedSwitchCapture != nil else {
                self.disarm(); self.abort(token, "请先在主界面选择当前订阅的策略组；未开始测速。"); return
            }
            self.verifyAndLaunch(batch, token: token, scheduled: false, switching: switching)
        }
    }
    @objc private func toggleSchedule(_ sender: Any?) {
        guard !closed else { return }
        if schedule.isArmed {
            disarm("定时授权已撤销；已通过最终检查的切换请求仍可能发送或已发出，请在 Verge 核实。")
            updateControls(); return
        }
        guard !busy, !groupRefreshInFlight, intervals.indices.contains(intervalPopup.indexOfSelectedItem) else { return }
        if patrolSchedule.isArmed { disarmPatrol() }
        funnelStage = 0; funnelPromotedSelection = nil; cancelled = false; pendingWinner = nil; pendingManual = nil; manualSwitchDisarmedSchedule = false
        let switching = autoSwitch.state == .on
        let selectedCapture = switching ? selectedGroupCapture() : nil
        let interval = intervals[intervalPopup.indexOfSelectedItem], title = intervalPopup.titleOfSelectedItem ?? ""
        prepare { [weak self] batch in
            guard let self = self, !self.closed else { return }
            guard !self.cancelled, let batch = batch, self.describe(batch) != nil,
                  !switching || !self.switchOutcomeUnknown else {
                self.busy = false; self.updateControls(); self.status.stringValue = "已停止或订阅无效；未启用定时。"; return
            }
            // The main window shows the interval, target traffic and switch option;
            // pressing Enable is the user's recurring-run authorization.
            let finishArming: (MultiSwitchCapture?) -> Void = { capture in
                guard !self.closed else { return }
                guard !self.cancelled, !switching || !multiBatchIncludesCurrent(batch) || capture != nil else {
                    self.disarm(); self.busy = false; self.updateControls(); self.status.stringValue = "未授权或无法确认策略组，未启用定时。"; return
                }
                let root = self.root
                DispatchQueue.global(qos: .userInitiated).async {
                    let valid = (try? multiRevalidate(root: root, batch: batch)) != nil
                    DispatchQueue.main.async {
                        guard !self.closed else { return }
                        self.busy = false
                        guard valid, !self.cancelled, (try? self.schedule.arm(interval: interval, now: TestSchedule.monotonicNow())) != nil else {
                            self.disarm(); self.updateControls(); self.status.stringValue = "订阅已变化或定时无效，未启用。"; return
                        }
                        self.armedBatch = batch; self.armedSwitch = capture; self.scheduleButton.title = "停止定时"
                        self.scheduleStatus.stringValue = "每 \(title) 定时 · 支持托盘后台"
                        self.scheduleStatus.toolTip = "定时：每 \(title) 运行（支持托盘后台运行，退出应用后停止；每次消耗流量）"
                        if let capture = capture {
                            self.status.stringValue = "定时已启用，首次在一个间隔后运行；持续授权策略组 ‘\(capture.groupName)’ 自动切换，可能覆盖其后的手动选点。"
                        } else {
                            self.status.stringValue = "定时已启用，首次在一个间隔后运行；未授权当前策略组自动切换。"
                        }
                        self.updateControls()
                    }
                }
            }
            if switching && multiBatchIncludesCurrent(batch) { self.preflight(batch, authorized: selectedCapture, token: nil, scheduled: false, completion: finishArming) }
            else { finishArming(nil) }
        }
    }
    private func pollSchedule() {
        guard !closed else { return }
        switch schedule.pollDue(now: TestSchedule.monotonicNow(), externalBusy: busy || groupRefreshInFlight) {
        case .started(let token):
            guard let batch = armedBatch else { disarm(); _ = schedule.finishRun(token, now: TestSchedule.monotonicNow()); return }
            if viewMode == .history { setViewMode(.live, announce: false) }
            activeRunKind = .normal; currentRunSource = .scheduled
            funnelStage = 0; funnelPromotedSelection = nil; cancelled = false; runFailure = false; runScheduled = true; runCapture = nil; pendingWinner = nil; pendingManual = nil; manualSwitchDisarmedSchedule = false
            activeToken = token; busy = true; updateControls()
            status.stringValue = "定时到期，正在核对已确认的订阅快照…"
            verifyAndLaunch(batch, token: token, scheduled: true, switching: autoSwitch.state == .on)
        case .skippedBusy: status.stringValue = "操作或策略组刷新尚未结束，本次定时已跳过，不会补跑。"
        case .invalidTime: disarm("定时时间无效，已停止。")
        default: break
        }
    }
    private func verifyAndLaunch(_ batch: MultiPreparedBatch, token: TestSchedule.RunToken, scheduled: Bool, switching: Bool) {
        runSwitchRequested = switching
        let needsCapture = switching && multiBatchIncludesCurrent(batch)
        let root = self.root
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let valid = (try? multiRevalidate(root: root, batch: batch)) != nil
            DispatchQueue.main.async { [weak self] in
                guard let self = self, !self.closed, self.activeToken == token else { return }
                guard valid, self.allowed(token, scheduled: scheduled), !switching || !self.switchOutcomeUnknown,
                      !scheduled || !needsCapture || self.armedSwitch != nil else {
                    self.disarm(); self.abort(token, "已停止，或订阅、配置、控制器状态失效；未开始测速。")
                    return
                }
                guard needsCapture else { self.runCapture = nil; self.launch(batch, token: token); return }
                let authorized = scheduled ? self.armedSwitch : self.requestedSwitchCapture
                self.preflight(batch, authorized: authorized, token: token, scheduled: scheduled) { capture in
                    guard self.activeToken == token else { return }
                    guard self.allowed(token, scheduled: scheduled), let capture = capture else {
                        self.disarm(); self.abort(token, "未授权或无法确认当前订阅、控制器和策略组；未开始测速。")
                        return
                    }
                    // Re-fetch the group displayed before the button press.
                    // The displayed `now` must not be silently rebased if
                    // another client changes it before this one-off run.
                    if !scheduled {
                        self.preflight(batch, authorized: capture, token: token, scheduled: false) { fresh in
                            guard self.activeToken == token else { return }
                            guard self.allowed(token, scheduled: false), let fresh = fresh,
                                  multiBytesEqual(fresh.now, capture.now) else {
                                self.disarm(); self.abort(token, "授权后环境已变化；未开始测速。")
                                return
                            }
                            self.runCapture = fresh; self.launch(batch, token: token)
                        }
                    } else {
                        self.runCapture = capture; self.launch(batch, token: token)
                    }
                }
            }
        }
    }
    private func workerURL() -> URL? {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/clash-speedtest")
        var info = stat()
        guard lstat(url.path, &info) == 0, multiIsRegular(info), FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        return url
    }
    private func launch(_ batch: MultiPreparedBatch, token: TestSchedule.RunToken) {
        guard let executable = workerURL() else {
            disarmActiveSchedule(); abort(token, "测速组件缺失或不可执行；未启动测速，定时已停止。"); return
        }
        let jobs = multiJobs(batch)
        let candidateRows: [MultiRow]?
        if activeRunKind == .patrol || currentRunSource == .retest {
            candidateRows = multiPatrolRows(rows, jobs: jobs)
        } else if funnelStage == 2 {
            candidateRows = multiFunnelStage2Rows(rows, jobs: jobs)
        } else {
            candidateRows = multiRunRows(rows, jobs: jobs)
        }
        guard let newRows = candidateRows, jobs.count == batch.jobCount else {
            disarmActiveSchedule(); abort(token, "节点列表与本次任务不一致；未启动测速。"); return
        }
        let highlighted = highlightedIdentity()
        currentBatch = batch
        liveProgressByIdentity.removeAll()
        liveSpeedSamples.removeAll()
        completedSpeedSamples.removeAll()
        lastLiveStatusUpdateAt = 0
        testingMotionPhase = 0
        runIdentities = Set(jobs.map { MultiIdentity(profile: $0.profileIdentity, node: $0.nodeName) })
        runJobIdentity = Dictionary(uniqueKeysWithValues: jobs.map { ($0.index, MultiIdentity(profile: $0.profileIdentity, node: $0.nodeName)) })
        rows = newRows; reloadVisibleRows(preserving: highlighted)
        cancelLaunchChecks()
        let authorization = MultiSwitchAuthorization()
        launchCheckAuthorization = authorization; launchCheckFailure = nil
        let root = self.root, scheduled = runScheduled
        let runner = MultiBatchRunner(executable: executable, jobs: jobs, parallel: batch.parallel,
            asyncPreLaunch: { [weak self] _, completion in
                guard let self = self, self.allowed(token, scheduled: scheduled), authorization.permits() else {
                    completion(false); return
                }
                self.launchChecks.submit(timeout: 15, work: {
                    guard authorization.permits() else { return false }
                    let valid = (try? multiQuickRevalidate(root: root, batch: batch,
                                                           mayContinue: { authorization.permits() })) != nil
                    return valid && authorization.permits()
                }, completion: { [weak self] outcome in
                    guard let self = self, self.allowed(token, scheduled: scheduled), authorization.permits() else {
                        completion(false); return
                    }
                    switch outcome {
                    case .passed: completion(true)
                    case .cancelled: completion(false)
                    case .failed, .timedOut:
                        self.runFailure = true
                        let isPatrol = (self.activeRunKind == .patrol)
                        let kindLabel = isPatrol ? "智能巡检" : "定时"
                        self.launchCheckFailure = outcome == .timedOut
                            ? "订阅校验超时；未启动后续节点，\(kindLabel)已停止。"
                            : "订阅或配置已变化；未启动后续节点，\(kindLabel)已停止。"
                        authorization.revoke()
                        self.disarmActiveSchedule(); self.cancelLaunchChecks(); completion(false)
                    }
                })
            },
            onProgress: { [weak self] job, progress in self?.receiveProgress(job, progress: progress, token: token) },
            onResult: { [weak self] job, result in self?.receive(job, result: result, token: token) },
            onFinish: { [weak self] summary in self?.finished(summary, token: token) })
        let stageDesc = activeRunKind == .patrol ? "智能巡检" : (funnelStage == 1 ? "一阶段初筛" : (funnelStage == 2 ? "二阶段加压决选" : "测速中"))
        self.runner = runner; status.stringValue = "\(stageDesc)：全局最多 \(batch.parallel) 个节点，可停止。"
        updateControls(); startTestingMotionTimerIfNeeded(); runner.start()
    }
    private func startTestingMotionTimerIfNeeded() {
        guard !closed, busy, currentBatch != nil, !MultiPalette.reducesMotion else {
            stopTestingMotionTimer()
            return
        }
        guard testingMotionTimer == nil else { return }
        let timer = Timer(timeInterval: 0.06, repeats: true) { [weak self] _ in
            self?.tickTestingMotion()
        }
        RunLoop.main.add(timer, forMode: .common)
        testingMotionTimer = timer
    }
    private func stopTestingMotionTimer() {
        testingMotionTimer?.invalidate()
        testingMotionTimer = nil
        testingMotionPhase = 0
    }
    private func tickTestingMotion() {
        guard !closed, busy, currentBatch != nil, !MultiPalette.reducesMotion else {
            stopTestingMotionTimer()
            progressView.setMeasuring(false, motionPhase: 0)
            return
        }
        testingMotionPhase = (testingMotionPhase + 0.045).truncatingRemainder(dividingBy: 1.0)
        progressView.setMeasuring(true, motionPhase: testingMotionPhase)
        updateVisibleTestingCells()
        if !liveProgressByIdentity.isEmpty,
           ProcessInfo.processInfo.systemUptime - lastLiveStatusUpdateAt >= 0.15 {
            updateLiveStatusText()
        }
    }
    private func updateLiveStatusText() {
        guard !closed, busy, currentBatch != nil, !liveProgressByIdentity.isEmpty else { return }
        lastLiveStatusUpdateAt = ProcessInfo.processInfo.systemUptime
        let done = rows.filter { runIdentities.contains($0.identity) && $0.state != "等待" }.count
        let stageDesc = activeRunKind == .patrol ? "智能巡检" : (funnelStage == 1 ? "一阶段初筛" : (funnelStage == 2 ? "二阶段加压决选" : "测速中"))
        let activeLive = liveProgressByIdentity.values
        let downloading = activeLive.filter { $0.phase == .download }
        if !downloading.isEmpty {
            let totalMiB = downloading.reduce(0.0) { $0 + $1.bytesPerSecond } / 1_048_576
            let avgPct = Int(round(downloading.reduce(0.0) {
                $0 + ($1.expectedBytes > 0 ? min(1.0, Double($1.receivedBytes) / Double($1.expectedBytes)) : 0)
            } / Double(downloading.count) * 100))
            status.stringValue = totalMiB > 0
                ? String(format: "%@：已完成 %d / %d · 进行中 %d 个（%d%% · 实时 %.2f MiB/s）", stageDesc, done, runIdentities.count, activeLive.count, avgPct, totalMiB)
                : "\(stageDesc)：已完成 \(done) / \(runIdentities.count) · 进行中 \(activeLive.count) 个（连接下载中…）"
        } else {
            status.stringValue = "\(stageDesc)：已完成 \(done) / \(runIdentities.count) · 正在探测 \(activeLive.count) 个节点延迟…"
        }
    }
    private func configureTestingSpeedCell(_ cell: MultiSpeedBarCellView, item: MultiRow) {
        let phase = MultiPalette.reducesMotion ? 0 : testingMotionPhase
        if let live = liveProgressByIdentity[item.identity] {
            if live.phase == .head {
                cell.configure(text: "探测延迟…", fraction: 0, isTesting: true, isActiveTesting: true, motionPhase: phase)
            } else {
                let frac = live.expectedBytes > 0 ? CGFloat(min(1.0, max(0.0, Double(live.receivedBytes) / Double(live.expectedBytes)))) : 0
                let text = live.bytesPerSecond > 0 ? String(format: "%.2f MiB/s", live.bytesPerSecond / 1_048_576) : "连接下载…"
                cell.configure(text: text, fraction: frac, isTesting: true, isActiveTesting: true, motionPhase: phase)
            }
        } else if liveProgressByIdentity.isEmpty {
            cell.configure(text: "测速中…", fraction: 0, isTesting: true, isActiveTesting: true, motionPhase: phase)
        } else {
            cell.configure(text: "排队中", fraction: 0, isTesting: true, isActiveTesting: false, motionPhase: 0)
        }
    }
    private func testingScoreBadge(for item: MultiRow) -> (text: String, color: NSColor) {
        if let live = liveProgressByIdentity[item.identity] {
            if live.phase == .head {
                return ("探测中", MultiPalette.accent)
            }
            let pct = live.expectedBytes > 0 ? min(99, max(0, Int(round(Double(live.receivedBytes) / Double(live.expectedBytes) * 100)))) : 0
            return (pct > 0 ? "下载 \(pct)%" : "下载中…", MultiPalette.accent)
        }
        return liveProgressByIdentity.isEmpty ? ("队列中", MultiPalette.muted) : ("排队中", MultiPalette.faint)
    }
    private func updateVisibleTestingCells() {
        guard busy, currentBatch != nil else { return }
        let speedCol = resultTable.column(withIdentifier: NSUserInterfaceItemIdentifier("speed"))
        let scoreCol = resultTable.column(withIdentifier: NSUserInterfaceItemIdentifier("score"))
        let visible = resultTable.rows(in: resultTable.visibleRect)
        guard visible.length > 0 else { return }
        let lower = max(0, visible.location)
        let upper = min(visibleRows.count, visible.location + visible.length)
        for r in lower..<upper {
            let rowIdx = visibleRows[r]
            guard rows.indices.contains(rowIdx) else { continue }
            let item = rows[rowIdx]
            guard runIdentities.contains(item.identity) && item.state == "等待" else { continue }
            if let rv = resultTable.rowView(atRow: r, makeIfNecessary: false) as? MultiResultRowView {
                let active = liveProgressByIdentity[item.identity] != nil || liveProgressByIdentity.isEmpty
                if rv.isActiveTesting != active { rv.isActiveTesting = active }
            }
            if speedCol >= 0, let speedCell = resultTable.view(atColumn: speedCol, row: r, makeIfNecessary: false) as? MultiSpeedBarCellView {
                configureTestingSpeedCell(speedCell, item: item)
            }
            if scoreCol >= 0, let scoreCell = resultTable.view(atColumn: scoreCol, row: r, makeIfNecessary: false),
               let lbl = scoreCell.viewWithTag(9001) as? NSTextField {
                let badge = testingScoreBadge(for: item)
                if lbl.stringValue != badge.text { lbl.stringValue = badge.text }
                if lbl.textColor != badge.color { lbl.textColor = badge.color }
            }
        }
    }
    func receiveProgress(_ job: MultiBatchJob, progress: MultiBatchProgress, token: TestSchedule.RunToken) {
        let identity = MultiIdentity(profile: job.profileIdentity, node: job.nodeName)
        guard !closed, busy, activeToken == token, runJobIdentity[job.index] == identity,
              runIdentities.contains(identity),
              rows.contains(where: { $0.identity == identity && $0.state == "等待" }) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let previous = liveProgressByIdentity[identity]
        liveProgressByIdentity[identity] = MultiLiveProgress(
            phase: progress.phase,
            receivedBytes: progress.receivedBytes,
            expectedBytes: progress.expectedBytes,
            bytesPerSecond: progress.bytesPerSecond,
            updatedAt: now
        )
        if progress.phase == .download && progress.bytesPerSecond > 0 {
            var samples = liveSpeedSamples[identity] ?? []
            samples.append(CGFloat(progress.bytesPerSecond / 1_048_576))
            if samples.count > 24 { samples.removeFirst(samples.count - 24) }
            liveSpeedSamples[identity] = samples
        }
        startTestingMotionTimerIfNeeded()
        updateVisibleTestingCells()
        updateDockAndProgressState()
        updateChampionCard()
        if previous?.phase != progress.phase || now - lastLiveStatusUpdateAt >= 0.15 {
            updateLiveStatusText()
        }
    }
    private func receive(_ job: MultiBatchJob, result: MultiBatchResult, token: TestSchedule.RunToken) {
        let identity = MultiIdentity(profile: job.profileIdentity, node: job.nodeName)
        guard !closed, activeToken == token, runJobIdentity[job.index] == identity, runIdentities.contains(identity),
              let index = rows.firstIndex(where: { $0.identity == identity && $0.state == "等待" }) else { return }
        liveProgressByIdentity.removeValue(forKey: identity)
        if let samples = liveSpeedSamples.removeValue(forKey: identity), samples.count >= 2 {
            completedSpeedSamples[identity] = samples
        }
        let measurement = multiDecode(result, job: job)
        // One unreachable or unsupported node does not invalidate independent
        // complete measurements from other nodes. Systemic launch/configuration
        // failures still stop the queue and disarm unattended runs.
        switch result {
        case .failure(.launchFailed), .failure(.invalidJob):
            runFailure = true; disarmActiveSchedule("测速组件无法启动，自动任务已停止。"); cancelLaunchChecks(); runner?.cancel()
        default: break
        }
        if measurement == nil, case .success = result { runFailure = true; disarmActiveSchedule("测速结果无效，自动任务已停止。") }
        rows[index].measurement = measurement
        rows[index].testedAt = Date()
        if case .cancelled = result { rows[index].state = "已取消" }
        else if measurement?.score == nil {
            if let m = measurement {
                rows[index].state = VerifiedMeasurement.humanFailureLabel(
                    for: m.failReason,
                    headSuccesses: m.headSuccesses,
                    receivedBytes: m.receivedBytes
                )
            } else {
                rows[index].state = "连不上"
            }
        }
        else if rows[index].eligibleScore == nil { rows[index].state = "信息项（不参与排名）" }
        else { rows[index].state = "有效" }
        if case .cancelled = result {} else { cacheRowTelemetry(rows[index]) }
        if case .cancelled = result {
        } else if multiAutomaticNodeIsCandidate(job.nodeName) {
            let option = currentBatch?.profiles.first(where: { $0.option.id == job.profileIdentity })?.option
                ?? registry.first(where: { $0.id == job.profileIdentity })
            if let option {
                let record = TelemetrySampleRecord(
                    timestamp: Date().timeIntervalSince1970,
                    profileUID: option.uid,
                    profileName: option.name,
                    nodeName: job.nodeName,
                    nodeType: measurement?.nodeType ?? "—",
                    source: currentRunSource,
                    requestedBytes: job.options.downloadBytes,
                    streams: job.options.streams,
                    downloadComplete: measurement?.downloadComplete ?? false,
                    downloadBytesPerSecond: measurement?.downloadBytesPerSecond ?? 0,
                    latencyMilliseconds: measurement?.latencyMilliseconds ?? 0,
                    jitterMilliseconds: measurement?.jitterMilliseconds ?? 0,
                    headAttempts: measurement?.headAttempts ?? 6,
                    headSuccesses: measurement?.headSuccesses ?? 0,
                    compositeScore: rows[index].eligibleScore
                )
                telemetryStore.recordSampleAsync(record)
            }
        }
        let highlighted = highlightedIdentity()
        recentlyScoredIdentities.insert(identity)
        reloadVisibleRows(preserving: highlighted)
        if let visRow = visibleRows.firstIndex(where: { rows[$0].identity == identity }),
           let rv = resultTable.rowView(atRow: visRow, makeIfNecessary: false) as? MultiResultRowView {
            rv.triggerFlash(success: rows[index].eligibleScore != nil, duration: 0.32)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(320)) { [weak self] in
            guard let self = self, !self.closed else { return }
            self.recentlyScoredIdentities.remove(identity)
            if let visRow = self.visibleRows.firstIndex(where: { self.rows[$0].identity == identity }),
               let rv = self.resultTable.rowView(atRow: visRow, makeIfNecessary: false) as? MultiResultRowView {
                rv.isRecentlyScored = false
            }
        }
        copyButton.isEnabled = true
        let done = rows.filter { runIdentities.contains($0.identity) && $0.state != "等待" }.count
        let stageDesc = activeRunKind == .patrol ? "智能巡检" : (funnelStage == 1 ? "一阶段初筛" : (funnelStage == 2 ? "二阶段加压决选" : "测速中"))
        status.stringValue = activeRunKind == .patrol ? "\(stageDesc)：已处理 \(done) / \(runIdentities.count)；结果将归档至长效优选榜。" : "\(stageDesc)：已处理 \(done) / \(runIdentities.count)；完成后按综合评分排序。"
        updateDockAndProgressState()
        updateChampionCard()
    }
    private func finished(_ summary: MultiBatchSummary, token: TestSchedule.RunToken) {
        guard !closed, activeToken == token else { return }
        runner = nil; cancelLaunchChecks()
        liveProgressByIdentity.removeAll()
        liveSpeedSamples.removeAll()
        stopTestingMotionTimer()
        if summary.cancelled || cancelled {
            funnelStage = 0; funnelPromotedSelection = nil
            for i in rows.indices where rows[i].state == "等待" { rows[i].state = "已取消" }
            if activeRunKind == .patrol {
                cachedPatrolBytesToday = telemetryStore.patrolBytesUsedToday()
                reloadVisibleRows(preserving: highlightedIdentity())
                disarmPatrol(); abort(token, launchCheckFailure ?? "智能巡检已停止。")
                return
            }
            clearSortColumn()
            let highlighted = highlightedIdentity(); rows = multiRank(rows); reloadVisibleRows(preserving: highlighted)
            disarm(); abort(token, launchCheckFailure ?? "测速已停止；未发起后续切换。")
            return
        }
        for i in rows.indices where rows[i].state == "等待" { rows[i].state = "无效" }
        if activeRunKind == .patrol {
            cachedPatrolBytesToday = telemetryStore.patrolBytesUsedToday()
            reloadVisibleRows(preserving: highlightedIdentity())
            if viewMode == .history { refreshHistoryLeaderboard() }
            if runFailure {
                disarmPatrol()
                abort(token, launchCheckFailure ?? "智能巡检因测速组件或配置校验异常已停止。")
                return
            }
            let testedCount = runIdentities.count
            let usedMiB = Int(ceil(Double(cachedPatrolBytesToday) / 1_048_576.0))
            let quotaMiB = currentPatrolQuotaBytes / 1_048_576
            patrolLastSummaryText = "本次 \(testedCount) 节点 · 今日 \(usedMiB)/\(quotaMiB) MiB"
            let autoActive = patrolSchedule.isArmed && patrolAutoSwitch.state == .on && !switchOutcomeUnknown
            abort(token, autoActive
                  ? "智能巡检完成：已更新 \(testedCount) 个节点，正在评估长效优选防抖切换…"
                  : "智能巡检完成：已更新 \(testedCount) 个节点（今日 \(usedMiB)/\(quotaMiB) MiB，不改变节点勾选）。")
            if autoActive {
                evaluatePatrolAutoSwitchAfterTick()
            }
            return
        }
        clearSortColumn()
        let highlighted = highlightedIdentity(); rows = multiRank(rows); reloadVisibleRows(preserving: highlighted)
        if viewMode == .history { refreshHistoryLeaderboard() }
        if funnelStage == 1, !runFailure, let batch = currentBatch, summary.attempted == batch.jobCount,
           let size20Index = sizeValues.firstIndex(of: 20 * 1_048_576) {
            let promoted = multiFunnelPromotedIdentities(rows: rows, runIdentities: runIdentities, topCount: multiFunnelMaxPromoted)
            if promoted.isEmpty {
                funnelStage = 0; funnelPromotedSelection = nil
                disarm(); abort(token, "初筛结束，没有合格节点可晋级二阶段 20MiB 加压；未切换。")
                return
            }
            funnelStage = 2
            funnelPromotedSelection = promoted
            currentBatch = nil
            runIdentities = []
            runJobIdentity = [:]
            cascadeHighlightedIdentities = promoted
            parallelBox.stringValue = "1"; modePopup.selectItem(at: 1); sizePopup.selectItem(at: size20Index)
            reloadVisibleRows(preserving: highlighted); updateControls()
            for (visIdx, rowIdx) in visibleRows.enumerated() where rows.indices.contains(rowIdx) && promoted.contains(rows[rowIdx].identity) {
                if let rv = resultTable.rowView(atRow: visIdx, makeIfNecessary: false) as? MultiResultRowView {
                    rv.triggerFlash(success: false, duration: 0.55)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(600)) { [weak self] in
                guard let self, !self.closed else { return }
                self.cascadeHighlightedIdentities.removeAll()
                let visibleRange = self.resultTable.rows(in: self.resultTable.visibleRect)
                if visibleRange.length > 0 {
                    for r in visibleRange.location..<(visibleRange.location + visibleRange.length) {
                        (self.resultTable.rowView(atRow: r, makeIfNecessary: false) as? MultiResultRowView)?.isCascadeHighlighted = false
                    }
                }
            }
            prepare(nodeSelection: promoted,
                    statusMessage: "初筛完成，前 \(promoted.count) 名已自动晋级 20MiB 精确加压决选…") { [weak self] stage2Batch in
                guard let self = self, !self.closed, self.activeToken == token else { return }
                if self.cancelled {
                    self.funnelStage = 0; self.funnelPromotedSelection = nil
                    self.disarm(); self.abort(token, "测速已停止；未发起后续切换。"); return
                }
                guard self.allowed(token, scheduled: false), let stage2Batch = stage2Batch, self.describe(stage2Batch) != nil else {
                    self.funnelStage = 0; self.funnelPromotedSelection = nil
                    self.disarm(); self.abort(token, "二阶段晋级校验未通过；未启动加压复测。"); return
                }
                self.currentRunSource = .funnelStage2
                self.verifyAndLaunch(stage2Batch, token: token, scheduled: false, switching: self.runSwitchRequested)
            }
            return
        }
        funnelStage = 0; funnelPromotedSelection = nil
        guard !runFailure, let batch = currentBatch, summary.attempted == batch.jobCount,
              let winner = rows.first(where: { runIdentities.contains($0.identity) && $0.eligibleScore != nil }),
              let measurement = winner.measurement,
              let profile = batch.profiles.first(where: { $0.option.id == winner.identity.profile }) else {
            disarm(); abort(token, "测速失败或没有合格结果；定时已停止，未切换。") ; return
        }
        status.stringValue = "测速完成，正在重新核对订阅状态…"
        let root = self.root
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let valid = (try? multiRevalidate(root: root, batch: batch)) != nil
            DispatchQueue.main.async { [weak self] in
                guard let self = self, !self.closed, self.activeToken == token else { return }
                guard valid, self.allowed(token, scheduled: self.runScheduled) else {
                    self.disarm(); self.abort(token, "订阅已变化或操作已停止；结果仅供参考，未发起切换。"); return
                }
                guard self.runSwitchRequested else {
                    self.abort(token, "测速完成；自动切换关闭，未切换。")
                    return
                }
                let pending = MultiPendingWinner(profile: profile, node: winner.nodeName, measurement: measurement)
                if batch.registry.first(where: { $0.isCurrent })?.id != profile.option.id {
                    self.disarm()
                    if self.switchOutcomeUnknown {
                        self.abort(token, "最高分属于其他订阅，但此前 PUT 结果未知；本次应用中已禁用切换，请直接在 Verge 核对。")
                    } else {
                        self.pendingWinner = pending
                        self.abort(token, "最高分属于 ‘\(profile.option.name)’（UID：\(profile.option.uid)）；正在自动热切换订阅并继续应用，不改选次优。")
#if !MULTI_UI_TEST
                        self.continuePendingSwitchIfNeeded()
#endif
                    }
                } else if let capture = self.runCapture {
                    self.applyCurrentWinner(pending, batch: batch, capture: capture, token: token)
                } else {
                    self.abort(token, "测速完成，最高分属于当前订阅；本次自动切换关闭，未切换。")
                }
            }
        }
    }
    private func coordinator(_ winner: MultiPendingWinner, identity: MultiControllerIdentity) -> AssistedSwitchCoordinator {
        AssistedSwitchCoordinator(root: root, settings: ControllerSettings(socket: identity.path, secret: ""),
                                  winner: winner.measurement, nodeName: winner.node,
                                  profileUID: winner.profile.option.uid, profilePath: winner.profile.option.path,
                                  measuredYAML: winner.profile.data)
    }

    // The coordinator repeats profile/socket/group/member/now checks before
    // any PUT. In addition, compare its fresh preparation to the PRE-TEST now,
    // never merely to the new preparation itself.
    private func applyCurrentWinner(_ winner: MultiPendingWinner, batch: MultiPreparedBatch,
                                    capture: MultiSwitchCapture, token: TestSchedule.RunToken) {
        guard allowed(token, scheduled: runScheduled), !switchOutcomeUnknown else {
            disarm(); abort(token, "操作已停止，未发起切换。"); return
        }
        status.stringValue = "正在重新确认测速前的策略组状态…"
        let root = self.root
        DispatchQueue.global(qos: .userInitiated).async {
            let valid = (try? multiRevalidate(root: root, batch: batch)) != nil && multiLocalController(root: root) == capture.controller
            DispatchQueue.main.async {
                guard self.activeToken == token else { return }
                guard valid, self.allowed(token, scheduled: self.runScheduled) else {
                    self.disarm(); self.abort(token, "订阅或控制器已变化，未发起切换。"); return
                }
                let coordinator = self.coordinator(winner, identity: capture.controller)
                self.switchCoordinator = coordinator
                coordinator.prepare { preparation in
                    guard self.activeToken == token else { return }
                    guard self.allowed(token, scheduled: self.runScheduled), case .ready(let catalogue) = preparation else {
                        self.disarm(); self.abort(token, "当前订阅或控制器无法确认，未发起切换。"); return
                    }
                    let matches = catalogue.groups.filter { multiBytesEqual($0.name, capture.groupName) }
                    if matches.isEmpty {
                        let probe = ClashController(settings: ControllerSettings(socket: capture.controller.path, secret: ""))
                        probe.group(capture.groupName) { groupResult in
                            guard self.activeToken == token else { return }
                            guard self.allowed(token, scheduled: self.runScheduled) else {
                                self.disarm(); self.abort(token, "操作已停止，未发起切换。"); return
                            }
                            if case .success(let liveGroup) = groupResult,
                               multiBytesEqual(liveGroup.name, capture.groupName),
                               multiBytesEqual(liveGroup.now, capture.now),
                               !liveGroup.all.contains(where: { multiBytesEqual($0, winner.node) }),
                               liveGroup.all.contains(where: { member in capture.profile.names.contains(where: { multiBytesEqual($0, member) }) }) {
                                self.disarm()
                                self.abort(token, "最高分 ‘\(winner.node)’ 不在所选策略组 ‘\(capture.groupName)’ 中；测速完成，未发起切换。")
                                return
                            }
                            self.disarm()
                            self.abort(token, "测速期间策略组、当前节点或成员已变化；未发起切换。")
                        }
                        return
                    }
                    guard matches.count == 1,
                          multiCaptureMatches(capture, controller: capture.controller, profile: winner.profile,
                                              group: matches[0], winner: winner.node) else {
                        self.disarm(); self.abort(token, "测速期间策略组、当前节点或成员已变化；未发起切换。"); return
                    }
                    DispatchQueue.global(qos: .userInitiated).async {
                        let valid = (try? multiRevalidate(root: root, batch: batch)) != nil && multiLocalController(root: root) == capture.controller
                        DispatchQueue.main.async {
                            guard self.activeToken == token else { return }
                            guard valid, self.allowed(token, scheduled: self.runScheduled) else {
                                self.disarm(); self.abort(token, "操作已撤销或环境已变化；未发起切换。"); return
                            }
                            self.pendingWinner = nil; self.applying = true
                            let fullProfile = self.selectionPreview?.profiles.first(where: {
                                $0.option.id == winner.profile.option.id &&
                                $0.version == winner.profile.version &&
                                $0.data == winner.profile.data &&
                                multiBytesEqual($0.option.path, winner.profile.option.path)
                            }) ?? winner.profile
                            if !multiBytesEqual(capture.now, winner.node),
                               fullProfile.names.contains(where: { multiBytesEqual($0, capture.now) }) {
                                self.lastUndoSwitchChoice = MultiPickerChoice(profile: fullProfile, node: capture.now)
                                self.lastUndoTargetNodeName = winner.node
                            }
                            let authorization = MultiSwitchAuthorization(); self.switchAuthorization = authorization
                            self.updateControls()
                            coordinator.apply(group: capture.groupName, authorization: {
                                authorization.permits() && multiLocalController(root: root) == capture.controller &&
                                    multiProfileSnapshotMatches(root: root, profile: winner.profile) && authorization.permits()
                            }) { self.finishSwitch($0, token: token) }
                        }
                    }
                }
            }
        }
    }

    @objc private func resumeWinner(_ sender: Any?) {
        if let choice = pendingManual { beginManualSwitch(choice); return }
        guard !busy, !groupRefreshInFlight, !closed, !switchOutcomeUnknown, let winner = pendingWinner else { return }
#if !MULTI_UI_TEST
        if registry.first(where: { $0.isCurrent })?.id != winner.profile.option.id {
            runtimeSwitchProfile(winner.profile.option)
            return
        }
#endif
        guard let capture = selectedGroupCapture() else {
            status.stringValue = "请先在主界面选择当前订阅的策略组；尚未应用最高分。"
            updateControls()
            return
        }
        guard capture.profile.option.id == winner.profile.option.id,
              capture.profile.version == winner.profile.version, capture.profile.data == winner.profile.data,
              multiBytesEqual(capture.profile.option.path, winner.profile.option.path) else {
            status.stringValue = "目标订阅已变化；请刷新订阅和策略组后重试，尚未应用最高分。"
            return
        }
        guard let token = schedule.beginManualRun() else { return }
        disarm(); cancelled = false; runScheduled = false; pendingWinner = nil
        activeToken = token; busy = true; updateControls()
        status.stringValue = "正在重新检查目标订阅、快照和唯一控制器…"
        let root = self.root
        // Do not call multiRevalidate here: the user was explicitly instructed
        // to change `isCurrent` in Verge since the measurement was taken.
        DispatchQueue.global(qos: .userInitiated).async {
            let identity = multiProfileSnapshotMatches(root: root, profile: winner.profile) ?
                multiWaitForLocalController(root: root) : nil
            DispatchQueue.main.async {
                guard self.activeToken == token else { return }
                guard self.allowed(token, scheduled: false), let identity = identity else {
                    self.abort(token, "已停止或没有唯一可信的本地控制器；未发起切换。"); return
                }
                let coordinator = self.coordinator(winner, identity: identity)
                self.switchCoordinator = coordinator
                coordinator.prepare { preparation in
                    guard self.activeToken == token else { return }
                    guard self.allowed(token, scheduled: false) else { self.abort(token, "已停止；未发起切换。"); return }
                    guard case .ready(let catalogue) = preparation else {
                        let message: String
                        if case .manualProfileRequired = preparation {
                            self.pendingWinner = nil
                            message = "目标订阅未保持为当前订阅；未发起切换，请刷新后重试。"
                        } else { message = "目标 UID、路径、快照或控制器无法验证；未发起切换。" }
                        self.abort(token, message); return
                    }
                    let matches = catalogue.groups.filter { multiBytesEqual($0.name, capture.groupName) }
                    guard self.allowed(token, scheduled: false), matches.count == 1,
                          multiCaptureMatches(capture, controller: identity, profile: winner.profile,
                                              group: matches[0], winner: winner.node) else {
                        self.abort(token, "所示策略组、当前节点或成员已变化；请刷新后重试，未发起切换。"); return
                    }
                    DispatchQueue.global(qos: .userInitiated).async {
                        let same = multiLocalController(root: root) == identity
                        DispatchQueue.main.async {
                            guard self.activeToken == token else { return }
                            guard same, self.allowed(token, scheduled: false) else {
                                self.abort(token, "控制器已变化或操作已停止；未发起切换。"); return
                            }
                            self.pendingWinner = nil; self.applying = true
                            if !multiBytesEqual(capture.now, winner.node),
                               winner.profile.names.contains(where: { multiBytesEqual($0, capture.now) }) {
                                self.lastUndoSwitchChoice = MultiPickerChoice(profile: winner.profile, node: capture.now)
                                self.lastUndoTargetNodeName = winner.node
                            }
                            let authorization = MultiSwitchAuthorization(); self.switchAuthorization = authorization
                            self.updateControls()
                            coordinator.apply(group: capture.groupName, authorization: {
                                authorization.permits() && multiLocalController(root: root) == identity &&
                                    multiProfileSnapshotMatches(root: root, profile: winner.profile) && authorization.permits()
                            }) { self.finishSwitch($0, token: token) }
                        }
                    }
                }
            }
        }
    }

    // Manual selection is a separate intent: it may be unmeasured or failed and
    // never invents a VerifiedMeasurement or weakens automatic winner checks.
    private func beginManualSwitch(_ choice: MultiPickerChoice) {
        guard !busy, !groupRefreshInFlight, !closed, !switchOutcomeUnknown else { return }
#if !MULTI_UI_TEST
        if registry.first(where: { $0.isCurrent })?.id != choice.profile.option.id {
            manualSwitchDisarmedSchedule = manualSwitchDisarmedSchedule || schedule.isArmed
            disarm(); pendingWinner = nil; pendingManual = choice
            runtimeSwitchProfile(choice.profile.option)
            return
        }
#endif
        guard let capture = selectedGroupCapture(), capture.profile.option.id == choice.profile.option.id,
              capture.profile.version == choice.profile.version, capture.profile.data == choice.profile.data,
              multiBytesEqual(capture.profile.option.path, choice.profile.option.path) else {
            manualSwitchDisarmedSchedule = manualSwitchDisarmedSchedule || schedule.isArmed
            disarm(); pendingWinner = nil; pendingManual = choice
            status.stringValue = "请先在主界面选择当前订阅的策略组；未发起节点切换。" + (manualSwitchDisarmedSchedule ? " 原定时已停止。" : "")
            updateControls(); return
        }
        guard let token = schedule.beginManualRun() else { return }
        manualSwitchDisarmedSchedule = manualSwitchDisarmedSchedule || schedule.isArmed
        disarm(); cancelled = false; runScheduled = false; activeToken = token
        pendingWinner = nil; pendingManual = nil; busy = true; updateControls()
        status.stringValue = "正在确认手动选择的订阅、节点和唯一控制器…"
        let root = self.root
        DispatchQueue.global(qos: .userInitiated).async {
            let identity = multiProfileSnapshotMatches(root: root, profile: choice.profile) ?
                multiWaitForLocalController(root: root) : nil
            DispatchQueue.main.async {
                guard self.activeToken == token else { return }
                guard self.allowed(token, scheduled: false), let identity = identity else {
                    self.abort(token, "已停止或没有唯一可信的本地控制器；未发起切换。"); return
                }
                let coordinator = AssistedSwitchCoordinator(root: root,
                    settings: ControllerSettings(socket: identity.path, secret: ""), manualNodeName: choice.node,
                    profileUID: choice.profile.option.uid, profilePath: choice.profile.option.path,
                    measuredYAML: choice.profile.data)
                self.switchCoordinator = coordinator
                coordinator.prepare { preparation in
                    guard self.activeToken == token else { return }
                    guard self.allowed(token, scheduled: false) else { self.abort(token, "已停止；未发起切换。"); return }
                    guard case .ready(let catalogue) = preparation else {
                        if case .manualProfileRequired = preparation {
                            self.pendingManual = nil
                            self.abort(token, "目标订阅未保持为当前订阅；未发起节点切换，请刷新后重试。")
                        } else {
                            self.pendingManual = nil
                            self.abort(token, "目标订阅、节点快照或控制器无法验证；未发起切换。请重新选择节点。")
                        }
                        return
                    }
                    let matches = catalogue.groups.filter { multiBytesEqual($0.name, capture.groupName) }
                    guard self.allowed(token, scheduled: false), matches.count == 1,
                          multiCaptureMatches(capture, controller: identity, profile: choice.profile,
                                              group: matches[0], winner: choice.node) else {
                        self.abort(token, "所示策略组、当前节点或成员已变化；请刷新后重试，未发起切换。"); return
                    }
                    DispatchQueue.global(qos: .userInitiated).async {
                        let same = multiLocalController(root: root) == identity
                        DispatchQueue.main.async {
                            guard self.activeToken == token else { return }
                            guard same, self.allowed(token, scheduled: false) else {
                                self.abort(token, "控制器已变化或操作已停止；未发起切换。"); return
                            }
                            if !multiBytesEqual(capture.now, choice.node),
                               choice.profile.names.contains(where: { multiBytesEqual($0, capture.now) }) {
                                self.lastUndoSwitchChoice = MultiPickerChoice(profile: choice.profile, node: capture.now)
                                self.lastUndoTargetNodeName = choice.node
                            }
                            self.pendingManual = nil; self.applying = true
                            let authorization = MultiSwitchAuthorization(); self.switchAuthorization = authorization
                            self.updateControls()
                            coordinator.apply(group: capture.groupName, authorization: {
                                authorization.permits() && multiLocalController(root: root) == identity &&
                                    multiProfileSnapshotMatches(root: root, profile: choice.profile) && authorization.permits()
                            }) { self.finishSwitch($0, token: token) }
                        }
                    }
                }
            }
        }
    }

    private func refreshAfterProfileSwitch() {
        guard !busy, !closed else { return }
        guard let preview = selectionPreview else {
            refresh(preservingPending: true)
            return
        }
        invalidateGroups()
        busy = true; updateControls()
        let root = self.root, selected = self.selected
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let payload: (registry: [ProfileOption], registryData: Data, registryVersion: MultiFileVersion)? = {
                guard let (beforeData, beforeVersion) = try? multiReadRegistrySnapshot(root: root),
                      let newRegistry = try? ProfileRegistry.options(root: root),
                      let (afterData, afterVersion) = try? multiReadRegistrySnapshot(root: root),
                      beforeVersion == afterVersion, beforeData == afterData else { return nil }
                let byID = Dictionary(uniqueKeysWithValues: newRegistry.map { ($0.id, $0) })
                guard selected.allSatisfy({ byID[$0] != nil }) else { return nil }
                let intact = preview.profiles.allSatisfy { profile in
                    guard let updated = byID[profile.option.id],
                          multiBytesEqual(updated.path, profile.option.path),
                          updated.name.utf8.elementsEqual(profile.option.name.utf8) else { return false }
                    return multiProfileSnapshotMatches(root: root, profile: profile)
                }
                guard intact else { return nil }
                return (newRegistry, beforeData, beforeVersion)
            }()
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.closed else { return }
                self.busy = false
                guard let payload else {
                    self.refresh(preservingPending: true)
                    return
                }
                let optionByID = Dictionary(uniqueKeysWithValues: payload.registry.map { ($0.id, $0) })
                let updatedProfiles = preview.profiles.map { profile in
                    MultiProfileSnapshot(option: optionByID[profile.option.id] ?? profile.option,
                                         data: profile.data, version: profile.version, names: profile.names,
                                         nodeTypes: profile.nodeTypes, endpointHashes: profile.endpointHashes)
                }
                self.registry = payload.registry
                self.selectionPreview = MultiPreparedBatch(
                    registry: payload.registry,
                    registryData: payload.registryData,
                    registryVersion: payload.registryVersion,
                    profiles: updatedProfiles,
                    options: preview.options,
                    parallel: preview.parallel,
                    jobCount: preview.jobCount,
                    requestedBytes: preview.requestedBytes,
                    previewOnly: preview.previewOnly
                )
                self.recomputeDedupMetadata()
                if self.patrolSchedule.isArmed {
                    self.patrolArmedBatch = self.selectionPreview
                }
                self.profileTable.reloadData()
                self.updateControls()
                if !self.cancelled {
                    self.refreshGroups(nil)
                }
            }
        }
    }

#if !MULTI_UI_TEST
    private func continuePendingSwitchIfNeeded() {
        guard !busy, !groupRefreshInFlight, !closed, !switchOutcomeUnknown,
              pendingWinner != nil || pendingManual != nil else { return }
        // The current-profile and selected-group checks remain inside
        // resumeWinner. This helper only replaces the removed continuation
        // button with an automatic guarded continuation.
        resumeWinner(nil)
    }

    private func runtimeSwitchProfile(_ option: ProfileOption) {
        guard !busy, !closed else { return }
        runtimeSwitchGeneration &+= 1
        let generation = runtimeSwitchGeneration
        cancelled = false
        switchingProfile = true
        busy = true
        updateControls()
        status.stringValue = "正在通过 Clash Verge 运行时补丁切换 ‘\(option.name)’…"
        var completed = false
        let requestID = runtimeInjector.switchProfile(uid: option.uid) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, !self.closed, self.runtimeSwitchGeneration == generation else { return }
                completed = true
                self.activeSwitchRequestID = nil
                self.switchingProfile = false
                self.busy = false
                switch result {
                case .success(let switched):
                    guard switched.current.utf8.elementsEqual(option.uid.utf8) else {
                        self.pendingWinner = nil
                        self.pendingManual = nil
                        self.status.stringValue = "Clash Verge 未确认目标订阅；请手动核对。"
                        self.updateControls()
                        return
                    }
                    self.status.stringValue = "已热切换到 ‘\(switched.name)’；正在同步策略组并保留测速结果…"
                    self.refreshAfterProfileSwitch()
                case .failure(let error):
                    self.pendingWinner = nil
                    self.pendingManual = nil
                    self.status.stringValue = "运行时切换未确认：\(error.localizedDescription) 已停止后续节点应用，请核对 Clash 当前订阅。"
                    self.updateControls()
                }
            }
        }
        if !completed && runtimeSwitchGeneration == generation && switchingProfile {
            activeSwitchRequestID = requestID
        }
    }
#endif

    private func finishSwitch(_ outcome: AssistedSwitchResult, token: TestSchedule.RunToken) {
        guard activeToken == token else { return }
        let message: String
        switch outcome {
        case .confirmedNoOp:
            dockConfirmedUntil = Date().addingTimeInterval(2.6)
            message = "策略组本已选择目标节点；已确认，无需 PUT。"
        case .switched:
            dockConfirmedUntil = Date().addingTimeInterval(2.6)
            if let target = lastUndoTargetNodeName, !target.isEmpty {
                message = "✓ 已切换到「\(multiDisplayNodeName(target))」并生效。"
            } else {
                message = "✓ 已切换节点并生效。"
            }
        case .manualProfileRequired:
            lastUndoSwitchChoice = nil; lastUndoTargetNodeName = nil
            disarm(); message = "当前订阅已变化，未发起切换；定时已停止。"
        case .notAttempted:
            lastUndoSwitchChoice = nil; lastUndoTargetNodeName = nil
            disarm(); message = "环境或策略组校验失败；未发起 PUT，定时已停止。"
        case .outcomeUnknown:
            lastUndoSwitchChoice = nil; lastUndoTargetNodeName = nil
            disarm(); disarmPatrol(); switchOutcomeUnknown = true; pendingWinner = nil; pendingManual = nil; autoSwitch.state = .off; patrolAutoSwitch.state = .off
            message = "切换结果未知：PUT 可能已发生。定时已停止，本次运行不再尝试切换；请在 Verge 核对，切勿重试。"
            showWarning("切换结果未知", message)
        }
        let switchedNode = lastUndoTargetNodeName
        abort(token, message)
        switch outcome {
        case .confirmedNoOp, .switched:
            // Keep the displayed group's `now` current for the next one-click
            // operation without revoking an already armed recurring test.
            refreshGroups(true)
#if !MULTI_UI_TEST
            if case .switched = outcome, let switchedNode, !switchedNode.isEmpty {
                schedulePostSwitchHealthVerify(targetNode: switchedNode)
            }
#endif
        default: break
        }
    }

#if !MULTI_UI_TEST
    private func schedulePostSwitchHealthVerify(targetNode: String, attempt: Int = 1) {
        if attempt == 1 { postSwitchVerifyGen &+= 1 }
        let gen = postSwitchVerifyGen
        let delay: TimeInterval = attempt == 1 ? 2.5 : 3.5
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.closed, self.postSwitchVerifyGen == gen,
                  !self.busy, !self.groupRefreshInFlight,
                  let capture = self.selectedGroupCapture(),
                  multiBytesEqual(capture.now, targetNode) else { return }
            let controller = ClashController(settings: ControllerSettings(socket: capture.controller.path, secret: ""))
            controller.probeNodeDelay(node: targetNode, timeoutMs: 3500) { [weak self] probeResult in
                guard let self, !self.closed, self.postSwitchVerifyGen == gen else { return }
                switch probeResult {
                case .success(let delayMs):
                    self.lastHealthDelayMs = delayMs
                    self.healthProbeStatusText = "● 活跃正常 \(Int(round(delayMs)))ms"
                    self.healthProbeStatusColor = MultiPalette.success
                    self.status.stringValue = "✓ 已切换到「\(multiDisplayNodeName(targetNode))」并验证可用（\(Int(round(delayMs))) ms）。"
                    self.updatePatrolStatusText()
                    self.updateChampionCard()
                case .failure:
                    if attempt == 1 {
                        self.schedulePostSwitchHealthVerify(targetNode: targetNode, attempt: 2)
                    } else if self.lastUndoSwitchChoice != nil {
                        self.status.stringValue = "⚠ 新节点「\(multiDisplayNodeName(targetNode))」切后暂未响应，可点右下角「切回原节点」恢复。"
                    }
                }
            }
        }
    }
#endif

    private func abort(_ token: TestSchedule.RunToken, _ message: String) {
        guard activeToken == token else { return }
        liveProgressByIdentity.removeAll()
        liveSpeedSamples.removeAll()
        stopTestingMotionTimer()
        funnelStage = 0; funnelPromotedSelection = nil
        cancelLaunchChecks()
        if activeRunKind == .patrol {
            _ = patrolSchedule.finishRun(token, now: TestSchedule.monotonicNow())
        } else {
            _ = schedule.finishRun(token, now: TestSchedule.monotonicNow())
        }
        activeToken = nil; activeRunKind = .none; currentBatch = nil
        runCapture = nil; switchCoordinator = nil; switchAuthorization?.revoke(); switchAuthorization = nil; applying = false
        let disarmedNotice = manualSwitchDisarmedSchedule && !message.contains("定时已停止") ? " 原定时已停止。" : ""
        if pendingManual == nil { manualSwitchDisarmedSchedule = false }
        if let restore = pendingRetestRestore {
            pendingRetestRestore = nil
            let validIds = Set(rows.map(\.identity))
            if let priorSel = restore.selection {
                let intersected = priorSel.intersection(validIds)
                if !intersected.isEmpty { nodeSelection = intersected }
            }
            isApplyingPresetOverride = true
            parallelBox.stringValue = restore.parallel
            if (0...1).contains(restore.modeIndex) { modePopup.selectItem(at: restore.modeIndex) }
            if sizeValues.indices.contains(restore.sizeIndex) { sizePopup.selectItem(at: restore.sizeIndex) }
            isApplyingPresetOverride = false
        }
        let highlighted = highlightedIdentity()
        busy = false
        reloadVisibleRows(preserving: highlighted)
        status.stringValue = message + disarmedNotice
        updateControls()
    }
    @objc private func stop(_ sender: Any?) {
        guard busy else { return }
        // A request past its final guard may still be sent; revocation is not atomic with PUT.
        switchAuthorization?.revoke(); cancelled = true; pendingWinner = nil; pendingManual = nil
        if switchingProfile {
            runtimeSwitchGeneration &+= 1
            if let req = activeSwitchRequestID {
                activeSwitchRequestID = nil
#if !MULTI_UI_TEST
                runtimeInjector.cancelSwitch(req)
#endif
            }
            let highlighted = highlightedIdentity()
            switchingProfile = false
            busy = false
            disarm(); disarmPatrol(); cancelLaunchChecks(); runner?.cancel(); speedBatchRunner?.cancel()
            reloadVisibleRows(preserving: highlighted)
            updateControls()
            status.stringValue = "已停止热切换订阅；未继续应用节点。"
            return
        }
        if probingActive {
            probeRunner?.cancel()
            updateControls()
            status.stringValue = "正在停止 0 流量秒测延迟…"
            return
        }
        if speedBatchActive {
            speedBatchRunner?.cancel()
            updateControls()
            status.stringValue = "正在停止稳态测速…"
            return
        }
        if activeRunKind == .patrol { disarmPatrol() } else { disarm() }
        cancelLaunchChecks(); runner?.cancel(); updateControls()
        // The runner may finish synchronously during disarm; keep its final
        // status instead of falsely saying an already-idle operation is stopping.
        if busy {
            status.stringValue = applying ? "正在撤销授权；已通过最终检查的切换仍可能发送或已发出，请等待结果并核实。" : "正在停止并撤销尚未通过检查的授权；定时已停止。"
        }
    }
    private func cells(_ row: MultiRow) -> [String] {
        guard let m = row.measurement else {
            let fallbackType = row.effectiveNodeType ?? "—"
            if let alive = row.probeAlive {
                let lat = (alive && row.probeLatencyMs != nil) ? String(format: "%.1f ms", row.probeLatencyMs!) : "超时"
                let jit = (alive && row.probeJitterMs != nil) ? String(format: "%.1f ms", row.probeJitterMs!) : "—"
                let fail: String
                if let att = row.probeHeadAttempts, att > 0, let ok = row.probeHeadSuccesses {
                    fail = String(format: "%.0f%%", 100.0 * Double(att - ok) / Double(att))
                } else {
                    fail = "—"
                }
                return ["\(row.index + 1)", row.profileName, row.nodeName, fallbackType, "—", lat, fail, jit, row.state]
            }
            return ["\(row.index + 1)", row.profileName, row.nodeName, fallbackType, "—", "—", "—", "—", row.state]
        }
        let failures = m.headAttempts > 0 ? 100.0 * Double(m.headAttempts - m.headSuccesses) / Double(m.headAttempts) : 100
        let speed = String(format: "%.2f MiB/s", m.downloadBytesPerSecond / 1_048_576)
        let latency = String(format: "%.1f ms", m.latencyMilliseconds)
        let jitter = String(format: "%.1f ms", m.jitterMilliseconds)
        let score = m.score.map { String(format: "%.2f", $0) }
            ?? VerifiedMeasurement.humanFailureLabel(for: m.failReason, headSuccesses: m.headSuccesses, receivedBytes: m.receivedBytes)
        return ["\(row.index + 1)", row.profileName, row.nodeName, m.nodeType, speed, latency,
                String(format: "%.1f%%", failures), jitter, row.eligibleScore == nil && m.score != nil ? "\(score)（信息项）" : score]
    }
    func buildTSVExportPayload() -> (content: String, filename: String, isHistory: Bool)? {
        if viewMode == .history {
            guard !historyVisibleIndices.isEmpty else { return nil }
            let checkedIndices = historyVisibleIndices.filter { historySelection.contains(historySummaries[$0].identity) }
            let exportIndices = checkedIndices.isEmpty ? historyVisibleIndices : checkedIndices
            let header = "排名\t状态\t订阅\t节点\t类型\t稳健吞吐\t典型延迟\t可用率\t样本\t长效稳健分\t基础分\t健康扣分"
            let lines = exportIndices.enumerated().map { rankIdx, idx -> String in
                let s = historySummaries[idx]
                let tier = s.healthPenalty > 0 ? "扣分" : (s.isQualified ? "主力" : "待验")
                let speed = s.successCount > 0 ? String(format: "%.2f MiB/s", s.weightedMedianSpeedBytesPerSecond / 1_048_576) : "—"
                let lat = s.successCount > 0 ? String(format: "%.1f ms", s.weightedMedianLatencyMs) : "—"
                let avail = String(format: "%.0f%%", s.availabilityRate * 100)
                let fields = [
                    "\(rankIdx + 1)", tier, displayProfileName(for: s), s.nodeName,
                    s.nodeType.isEmpty ? "—" : s.nodeType, speed, lat, avail,
                    "\(s.successCount)/\(s.totalCount)",
                    String(format: "%.1f", s.longTermScore),
                    String(format: "%.1f", s.baseScore),
                    String(format: "%.1f", s.healthPenalty)
                ]
                return fields.map(multiTSVSafeCell).joined(separator: "\t")
            }
            return (([header] + lines).joined(separator: "\n"), "clash-history-results.tsv", true)
        }
        guard !rows.isEmpty else { return nil }
        let header = "原序号\t订阅\t节点\t类型\t已验证速度\tHEAD延迟\tHEAD失败率\tHEAD抖动\t综合分"
        let content = ([header] + rows.map { cells($0).map(multiTSVSafeCell).joined(separator: "\t") }).joined(separator: "\n")
        return (content, "clash-speed-results.tsv", false)
    }
    @objc private func copyResults(_ sender: Any?) {
        guard let payload = buildTSVExportPayload() else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(payload.content, forType: .string)
        copyButton.flashConfirmation(title: "已复制", symbol: "checkmark")
        status.stringValue = payload.isHistory
            ? "已复制长效优选榜；其中包含订阅与节点名称，请注意隐私。"
            : "已复制结果；其中包含订阅与节点名称，请注意隐私。"
    }
    @objc private func exportTSVFile(_ sender: Any?) {
        guard let payload = buildTSVExportPayload() else { return }
#if MULTI_UI_TEST
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(payload.content, forType: .string)
        copyButton.flashConfirmation(title: "已导出", symbol: "checkmark")
        status.stringValue = payload.isHistory
            ? "已导出长效优选 TSV 并复制到剪贴板；内容包含订阅与节点名称，请注意隐私。"
            : "已导出 TSV 并复制到剪贴板；内容包含订阅与节点名称，请注意隐私。"
#else
        let panel = NSSavePanel()
        panel.nameFieldStringValue = payload.filename
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.title = payload.isHistory ? "导出长效优选榜 TSV" : "导出测速结果 TSV"
        let finishExport: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self = self, !self.closed, response == .OK, let targetURL = panel.url else { return }
            let utf8BOM = "\u{FEFF}" + payload.content
            do {
                try Data(utf8BOM.utf8).write(to: targetURL, options: .atomic)
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(payload.content, forType: .string)
                self.copyButton.flashConfirmation(title: "已导出", symbol: "checkmark")
                self.status.stringValue = payload.isHistory
                    ? "已导出长效优选 TSV 并复制到剪贴板；内容包含订阅与节点名称，请注意隐私。"
                    : "已导出 TSV 并复制到剪贴板；内容包含订阅与节点名称，请注意隐私。"
            } catch {
                self.status.stringValue = "导出 TSV 文件失败，请检查保存目录权限。"
            }
        }
        panel.begin(completionHandler: finishExport)
#endif
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let table = notification.object as? NSTableView, table === resultTable else { return }
        if !reloadingVisibleRows, !busy, !groupRefreshInFlight {
            if viewMode == .history {
                let countSel = table.selectedRowIndexes.count
                if countSel > 1 {
                    status.stringValue = "长效榜已多选 \(countSel) 行；按空格勾选、⌘C 复制名称，或右键 / 点击上方按钮批量测速。"
                } else if historyVisibleIndices.indices.contains(table.selectedRow) {
                    let s = historySummaries[historyVisibleIndices[table.selectedRow]]
                    status.stringValue = "长效榜选中：\(displayProfileName(for: s)) / \(s.nodeName)（\(String(format: "%.1f", s.longTermScore)) 分）；按空格可多选，点击下方按钮可切换。"
                }
            } else if visibleRows.indices.contains(table.selectedRow) {
                let selected = rows[visibleRows[table.selectedRow]]
                status.stringValue = "选中：\(selected.profileName) / \(selected.nodeName)；点击下方切换按钮即执行。"
            }
        }
        updateControls()
    }
    private func centeredCell(_ field: NSTextField, align: NSTextAlignment = .left) -> NSView {
        field.alignment = align
        field.lineBreakMode = .byTruncatingTail
        field.translatesAutoresizingMaskIntoConstraints = false
        let cell = NSTableCellView()
        cell.textField = field
        cell.addSubview(field)
        let lead: CGFloat = align == .left ? 6 : 4
        let trail: CGFloat = align == .right ? -8 : -4
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: lead),
            field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: trail),
            field.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }
    private func nodeNameCell(_ name: String, isCurrentActive: Bool, toolTip: String? = nil,
                              tierBadge: (text: String, textColor: NSColor, fillColor: NSColor)? = nil) -> NSView {
        let field = NSTextField(labelWithString: multiDisplayNodeName(name))
        field.font = .systemFont(ofSize: 12.5, weight: isCurrentActive ? .semibold : .medium)
        field.textColor = MultiPalette.text
        field.lineBreakMode = .byTruncatingTail
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if !isCurrentActive && tierBadge == nil {
            field.toolTip = toolTip
            return centeredCell(field, align: .left)
        }
        var views: [NSView] = []
        if let tier = tierBadge {
            let tierLbl = NSTextField(labelWithString: tier.text)
            tierLbl.font = .systemFont(ofSize: 9.5, weight: .semibold)
            tierLbl.textColor = tier.textColor
            let tierPill = pillBadge(tierLbl, fill: tier.fillColor, fillAlpha: 1.0, cornerRadius: 5, hPad: 5, vPad: 1.5)
            tierPill.setContentHuggingPriority(.required, for: .horizontal)
            tierPill.setContentCompressionResistancePriority(.required, for: .horizontal)
            views.append(tierPill)
        }
        views.append(field)
        if isCurrentActive {
            let activeLbl = NSTextField(labelWithString: "当前")
            activeLbl.font = .systemFont(ofSize: 9.5, weight: .bold)
            activeLbl.textColor = MultiPalette.success
            let badge = pillBadge(activeLbl, fill: MultiPalette.successSurface, fillAlpha: 1.0, cornerRadius: 5, hPad: 5, vPad: 1.5)
            badge.setContentHuggingPriority(.required, for: .horizontal)
            badge.setContentCompressionResistancePriority(.required, for: .horizontal)
            views.append(badge)
        }
        let stack = row(views, spacing: 5)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let cell = NSTableCellView()
        cell.textField = field
        cell.toolTip = toolTip
        cell.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
            stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }
    private func badgeCell(_ text: String, textColor: NSColor, fillColor: NSColor, fillAlpha: CGFloat = 1.0,
                           font: NSFont, align: NSTextAlignment = .center, labelTag: Int = 0) -> NSView {
        let lbl = NSTextField(labelWithString: text)
        lbl.tag = labelTag
        lbl.font = font
        lbl.textColor = textColor
        lbl.lineBreakMode = .byTruncatingTail
        let pill = pillBadge(lbl, fill: fillColor, fillAlpha: fillAlpha, cornerRadius: 6, hPad: 7, vPad: 2)
        pill.translatesAutoresizingMaskIntoConstraints = false
        let cell = NSTableCellView()
        cell.addSubview(pill)
        var constraints = [pill.centerYAnchor.constraint(equalTo: cell.centerYAnchor)]
        if align == .right {
            constraints.append(pill.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6))
            constraints.append(pill.leadingAnchor.constraint(greaterThanOrEqualTo: cell.leadingAnchor, constant: 4))
        } else if align == .center {
            constraints.append(pill.centerXAnchor.constraint(equalTo: cell.centerXAnchor))
        } else {
            constraints.append(pill.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6))
        }
        NSLayoutConstraint.activate(constraints)
        return cell
    }
    func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView == profileTable { return registry.count }
        return viewMode == .history ? historyVisibleIndices.count : visibleRows.count
    }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        guard tableView == resultTable else { return nil }
        let rv = MultiResultRowView()
        rv.isAlternatingRow = (row % 2 == 1)
        let activeID = activeClashNodeIdentity()
        if viewMode == .history {
            if let activeID, historyVisibleIndices.indices.contains(row) {
                let s = historySummaries[historyVisibleIndices[row]]
                rv.isCurrentActiveNode = (MultiIdentity(profile: s.identity.profile, node: s.nodeName) == activeID)
            }
            return rv
        }
        if visibleRows.indices.contains(row), rows.indices.contains(visibleRows[row]) {
            let item = rows[visibleRows[row]]
            rv.isCurrentActiveNode = (activeID == item.identity)
            rv.isCascadeHighlighted = cascadeHighlightedIdentities.contains(item.identity)
            rv.isRecentlyScored = recentlyScoredIdentities.contains(item.identity)
            rv.isActiveTesting = busy && runIdentities.contains(item.identity) && item.state == "等待" && (liveProgressByIdentity[item.identity] != nil || liveProgressByIdentity.isEmpty)
        }
        return rv
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier.rawValue else { return nil }
        if tableView == profileTable {
            guard registry.indices.contains(row) else { return nil }
            if id == "select" {
                let check = NSButton(checkboxWithTitle: "", target: self, action: #selector(toggleProfile(_:)))
                check.imagePosition = .imageOnly; check.alignment = .center
                check.tag = row; check.state = selected.contains(registry[row].id) ? .on : .off; check.isEnabled = !busy
                return check
            }
            let option = registry[row]
            let cell = NSTableCellView()
            let icon = symbolIcon(option.isCurrent ? "dot.radiowaves.left.and.right" : "tray.full",
                                  color: option.isCurrent ? MultiPalette.accent : MultiPalette.muted, size: 11.5)
            let nameField = NSTextField(labelWithString: option.name)
            nameField.font = .systemFont(ofSize: 12.5, weight: option.isCurrent ? .semibold : .medium)
            nameField.textColor = MultiPalette.text
            nameField.lineBreakMode = .byTruncatingTail
            nameField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            var items: [NSView] = [icon, nameField, spacer()]
            if option.isCurrent {
                let activeLbl = NSTextField(labelWithString: "当前")
                activeLbl.font = .systemFont(ofSize: 10, weight: .semibold)
                activeLbl.textColor = MultiPalette.accent
                let activePill = pillBadge(activeLbl, fill: MultiPalette.accent, fillAlpha: 0.15, cornerRadius: 5, hPad: 6, vPad: 1.5)
                items.append(activePill)
            }
            let r = self.row(items, spacing: 6)
            r.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(r)
            NSLayoutConstraint.activate([
                r.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                r.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                r.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
            return cell
        }
        if viewMode == .history {
            guard historyVisibleIndices.indices.contains(row) else { return nil }
            let summary = historySummaries[historyVisibleIndices[row]]
            return historyTableCell(columnId: id, row: row, summary: summary)
        }
        guard visibleRows.indices.contains(row), rows.indices.contains(visibleRows[row]) else { return nil }
        let item = rows[visibleRows[row]]
        if id == "check" {
            let check = MultiNodeCheckbox(checkboxWithTitle: "", target: self, action: #selector(toggleNode(_:)))
            check.imagePosition = .imageOnly; check.alignment = .center
            check.nodeIdentity = item.identity; check.state = nodeSelection?.contains(item.identity) == true ? .on : .off
            check.isEnabled = !busy; return check
        }
        let ids = ["rank", "profile", "node", "type", "speed", "latency", "failure", "jitter", "score"]
        guard let index = ids.firstIndex(of: id) else { return nil }
        let text = cells(item)[index]
        if id == "type" && text != "—" {
            return badgeCell(text.uppercased(), textColor: MultiPalette.muted, fillColor: MultiPalette.elevated,
                             font: .monospacedSystemFont(ofSize: 9.5, weight: .semibold), align: .center)
        }
        if id == "node" {
            let isCurrentActive = (activeClashNodeIdentity() == item.identity)
            let dupBadge: (text: String, textColor: NSColor, fillColor: NSColor)? = (dedupEnabled && item.duplicateCount > 1)
                ? ("×\(item.duplicateCount)", MultiPalette.accent, MultiPalette.accent.withAlphaComponent(0.14))
                : nil
            let dupNote = (dedupEnabled && item.duplicateCount > 1)
                ? "\n已合并同入口 \(item.duplicateCount) 个重复节点：\(item.duplicateSources.joined(separator: " / "))"
                : ""
            let baseTip = isCurrentActive ? "当前 Clash Verge 策略组正在使用此节点" : item.nodeName
            return nodeNameCell(item.nodeName, isCurrentActive: isCurrentActive, toolTip: baseTip + dupNote, tierBadge: dupBadge)
        }
        if id == "rank" {
            let isRankedItem = (item.eligibleScore != nil || item.probeAlive == true)
            let showVisibleRank = (sortColumnIdentifier == nil && isRankedItem)
            let isTop = (row == 0 && sortColumnIdentifier == nil && isRankedItem) ||
                (item.eligibleScore != nil && item.eligibleScore == rows.compactMap(\.eligibleScore).max())
            let rankDisplay = showVisibleRank ? "\(row + 1)" : text
            let field = NSTextField(labelWithString: rankDisplay)
            field.font = .monospacedDigitSystemFont(ofSize: 12, weight: isTop ? .bold : .regular)
            field.textColor = isTop ? MultiPalette.accent : MultiPalette.muted
            if showVisibleRank && row != item.index {
                field.toolTip = "当前排名 #\(row + 1) · 原序号 #\(item.index + 1)"
            }
            return centeredCell(field, align: .center)
        }
        if id == "speed" {
            let isRowTesting = busy && runIdentities.contains(item.identity) && item.state == "等待"
            if let m = item.measurement {
                let cell = MultiSpeedBarCellView()
                let mib = m.downloadBytesPerSecond / 1_048_576
                let maxSpeedMiB = max(20.0, (rows.compactMap { $0.measurement?.downloadBytesPerSecond }.max() ?? 20_971_520) / 1_048_576)
                let isTop = (item.eligibleScore != nil && item.eligibleScore == rows.compactMap(\.eligibleScore).max())
                cell.configure(text: text, fraction: CGFloat(mib / maxSpeedMiB), isTesting: false, isTopRoute: isTop)
                return cell
            } else if isRowTesting {
                let cell = MultiSpeedBarCellView()
                configureTestingSpeedCell(cell, item: item)
                return cell
            }
        }
        if id == "latency", let m = item.measurement {
            let latColor: NSColor = m.latencyMilliseconds <= 80 ? MultiPalette.success : (m.latencyMilliseconds >= 260 ? MultiPalette.warning : MultiPalette.text)
            let field = label(text, size: 11.5, color: latColor, monospacedDigits: true)
            field.toolTip = String(format: "HEAD 延迟 %.1f ms（成功 %d/%d 次）", m.latencyMilliseconds, m.headSuccesses, m.headAttempts)
            return centeredCell(field, align: .right)
        }
        if id == "latency", item.measurement == nil, let alive = item.probeAlive {
            let latVal = item.probeLatencyMs ?? 0
            let latColor: NSColor = !alive ? MultiPalette.danger : (latVal <= 80 ? MultiPalette.success : (latVal >= 260 ? MultiPalette.warning : MultiPalette.text))
            let field = label(text, size: 11.5, color: latColor, monospacedDigits: true)
            field.toolTip = alive ? String(format: "0 流量探活延迟 %.1f ms（尚未下载测速）", latVal) : "0 流量探活超时/不可用"
            return centeredCell(field, align: .right)
        }
        if id == "failure" {
            let lossPct: Double?
            let lossTip: String?
            if let m = item.measurement, m.headAttempts > 0 {
                lossPct = 100.0 * Double(m.headAttempts - m.headSuccesses) / Double(m.headAttempts)
                lossTip = "HEAD 探测成功 \(m.headSuccesses)/\(m.headAttempts) 次"
            } else if let att = item.probeHeadAttempts, att > 0, let ok = item.probeHeadSuccesses {
                lossPct = 100.0 * Double(att - ok) / Double(att)
                lossTip = "0 流量探活成功 \(ok)/\(att) 次"
            } else {
                lossPct = nil
                lossTip = nil
            }
            if let pct = lossPct {
                let col: NSColor = pct > 20 ? MultiPalette.danger : (pct > 0 ? MultiPalette.warning : MultiPalette.muted)
                let weight: NSFont.Weight = pct > 0 ? .semibold : .regular
                let field = NSTextField(labelWithString: text)
                field.font = .monospacedDigitSystemFont(ofSize: 12, weight: weight)
                field.textColor = col
                field.toolTip = lossTip
                return centeredCell(field, align: .right)
            }
        }
        if id == "jitter" {
            let jitVal: Double? = item.measurement?.jitterMilliseconds ?? (item.probeAlive == true ? item.probeJitterMs : nil)
            if let jit = jitVal {
                let col: NSColor = jit >= 50 ? MultiPalette.danger : (jit >= 25 ? MultiPalette.warning : MultiPalette.muted)
                let field = NSTextField(labelWithString: text)
                field.font = .monospacedDigitSystemFont(ofSize: 12, weight: jit >= 25 ? .semibold : .regular)
                field.textColor = col
                field.toolTip = String(format: "延迟抖动 %.1f ms（越小越稳）", jit)
                return centeredCell(field, align: .right)
            }
        }
        if id == "score" {
            let hasScore = item.eligibleScore != nil
            if hasScore {
                let isTop = item.eligibleScore == rows.compactMap(\.eligibleScore).max()
                let tint: NSColor = isTop ? MultiPalette.accent : MultiPalette.text
                let display = isTop ? "★ \(text)" : text
                return badgeCell(display, textColor: tint, fillColor: .clear,
                                 font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold), align: .right)
            } else if busy && runIdentities.contains(item.identity) && item.state == "等待" {
                let badge = testingScoreBadge(for: item)
                return badgeCell(badge.text, textColor: badge.color, fillColor: .clear,
                                 font: .monospacedDigitSystemFont(ofSize: 11, weight: .semibold), align: .right, labelTag: 9001)
            } else if item.measurement == nil && text == "存活" {
                return badgeCell("● 探活存活", textColor: MultiPalette.success, fillColor: .clear,
                                 font: .systemFont(ofSize: 11, weight: .semibold), align: .right)
            } else if multiIsFailureState(text) || text.contains("失败") || text.contains("未完成") || text.contains("无效") || text.contains("不可用") {
                let cell = badgeCell(text, textColor: MultiPalette.danger, fillColor: .clear,
                                     font: .systemFont(ofSize: 11, weight: .semibold), align: .right)
                if item.measurement == nil && item.state.hasPrefix("初筛") {
                    cell.toolTip = "一阶段初筛记录（未晋级二阶段 20MiB 加压）"
                }
                return cell
            }
        }
        let fieldText = (id == "profile")
            ? compactProfileName(forProfileID: item.identity.profile, fallbackName: text)
            : text
        let field = NSTextField(labelWithString: fieldText)
        let align: NSTextAlignment = ["rank", "type"].contains(id) ? .center : ["speed", "latency", "failure", "jitter", "score"].contains(id) ? .right : .left
        if id == "node" {
            field.font = .systemFont(ofSize: 12.5, weight: .medium)
            field.textColor = MultiPalette.text
        } else if id == "profile" {
            field.font = .systemFont(ofSize: 12, weight: .regular)
            field.textColor = MultiPalette.muted
            field.toolTip = text
        } else if id == "speed" {
            field.font = .monospacedDigitSystemFont(ofSize: 12, weight: text == "—" ? .regular : .semibold)
            field.textColor = text == "—" ? MultiPalette.faint : MultiPalette.text
        } else {
            field.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            field.textColor = text == "—" ? MultiPalette.faint : MultiPalette.muted
            if id == "score" && item.measurement == nil && item.state.hasPrefix("初筛") {
                field.toolTip = "一阶段初筛记录（未晋级二阶段 20MiB 加压）"
            }
        }
        return centeredCell(field, align: align)
    }

    // MARK: - Long-Term Leaderboard, Rotating Patrol, and Passive Health Probe

    private func displayProfileName(for summary: TelemetryNodeSummary) -> String {
        if let current = registry.first(where: { $0.id == summary.identity.profile }) {
            return "\(current.name) [\(current.uid)]"
        }
        return "\(summary.profileName) [\(summary.profileUID)]"
    }

    private func compactProfileName(forProfileID id: Data, fallbackName: String? = nil, fallbackUID: String? = nil) -> String {
        var nameCounts: [String: Int] = [:]
        for opt in registry { nameCounts[opt.name, default: 0] += 1 }
        if let current = registry.first(where: { $0.id == id }) {
            if (nameCounts[current.name] ?? 0) > 1 {
                return "\(current.name) · \(String(current.uid.prefix(4)))"
            }
            return current.name
        }
        if let fallback = fallbackName, !fallback.isEmpty {
            if let uid = fallbackUID, !uid.isEmpty, (nameCounts[fallback] ?? 0) >= 1 {
                return "\(fallback) · \(String(uid.prefix(4)))"
            }
            return fallback
        }
        return fallbackUID ?? String(decoding: id, as: UTF8.self)
    }

    private func canResolveRegistryOption(for summary: TelemetryNodeSummary) -> Bool {
        registry.contains(where: { $0.id == summary.identity.profile })
    }

    private func heroHistorySummary() -> TelemetryNodeSummary? {
        if historyVisibleIndices.indices.contains(resultTable.selectedRow) {
            return historySummaries[historyVisibleIndices[resultTable.selectedRow]]
        }
        return historyVisibleIndices.first.map { historySummaries[$0] } ?? historySummaries.first
    }

    private func syncResultTableColumnsForViewMode() {
        resultTable.allowsMultipleSelection = (viewMode == .history)
        let titles: [String: String] = (viewMode == .history)
            ? ["check": "选择", "rank": "#", "profile": "订阅", "node": "节点名称", "type": "协议",
               "speed": "稳健吞吐", "latency": "典型延迟", "failure": "可用率", "jitter": "样本", "score": "长效稳健分"]
            : ["check": "测速", "rank": "#", "profile": "订阅", "node": "节点名称", "type": "协议",
               "speed": "验证吞吐", "latency": "延迟", "failure": "失败率", "jitter": "抖动", "score": "综合评分"]
        for col in resultTable.tableColumns {
            guard let title = titles[col.identifier.rawValue] else { continue }
            col.title = title
            if let headerCell = col.headerCell as? MultiTableHeaderCell {
                headerCell.stringValue = title
            }
        }
        syncSortHeaderIndicators()
    }

    private func setViewMode(_ target: MultiWorkbenchViewMode, announce: Bool = true) {
        patrolInfoPopover?.performClose(nil)
        guard viewMode != target else {
            if target == .history { refreshHistoryLeaderboard() }
            return
        }
        if !MultiPalette.reducesMotion {
            for targetView in [tableCardView, champCardView] {
                if let layer = targetView?.layer {
                    let tr = CATransition()
                    tr.type = .fade
                    tr.duration = 0.16
                    tr.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    layer.add(tr, forKey: "viewModeFade")
                }
            }
        }
        viewMode = target
        syncResultTableColumnsForViewMode()
        if target == .history {
            refreshHistoryLeaderboard(announce: announce)
        } else {
            reloadVisibleRows()
            if announce && !busy && !groupRefreshInFlight {
                status.stringValue = "已切换到实时测速视图。"
            }
            updateControls()
        }
    }

    @objc private func viewModeChanged(_ sender: NSButton) {
        guard let mode = MultiWorkbenchViewMode(rawValue: sender.tag) else { return }
        setViewMode(mode, announce: true)
    }

    @objc private func historyWindowChanged(_ sender: NSButton) {
        guard let windowChoice = TelemetryWindow(rawValue: sender.tag) else { return }
        historyWindow = windowChoice
        refreshHistoryLeaderboard(announce: true)
    }

    @objc private func toggleHistorySelectedOnly(_ sender: Any?) {
        historySelectedOnly.toggle()
        reloadVisibleHistoryRows()
        updateControls()
    }

    @objc private func filterHistory(_ sender: Any?) {
        reloadVisibleHistoryRows()
        updateControls()
    }

    @objc private func clearHistoryPressed(_ sender: Any?) {
        guard !busy else { return }
        let now = Date()
        if let deadline = clearHistoryConfirmDeadline, now < deadline {
            clearHistoryConfirmDeadline = nil
            clearHistoryConfirmTimer?.invalidate(); clearHistoryConfirmTimer = nil
            clearHistoryButton.title = "清空记录"
            telemetryStore.clearAllAsync { [weak self] in
                guard let self, !self.closed else { return }
                self.cachedPatrolBytesToday = 0
                self.patrolLastSummaryText = ""
                self.historySummaries = []
                self.historyVisibleIndices = []
                self.historySelection.removeAll()
                self.resultTable.reloadData()
                self.status.stringValue = "已清空全部长效历史记录与健康探测数据。"
                self.updateControls()
            }
            return
        }
        clearHistoryConfirmDeadline = now.addingTimeInterval(4.0)
        clearHistoryButton.title = "确认清空?"
        status.stringValue = "再次点击“确认清空?”将永久删除本地历史记录与健康扣分（4 秒后自动取消）。"
        clearHistoryConfirmTimer?.invalidate()
        clearHistoryConfirmTimer = Timer.scheduledTimer(withTimeInterval: 4.1, repeats: false) { [weak self] _ in
            guard let self, !self.closed else { return }
            self.clearHistoryConfirmDeadline = nil
            self.clearHistoryConfirmTimer = nil
            self.clearHistoryButton.title = "清空记录"
        }
    }

    private func refreshHistoryLeaderboard(announce: Bool = false) {
        historyRefreshGeneration &+= 1
        let gen = historyRefreshGeneration
        let targetWindow = historyWindow
        telemetryStore.computeSummariesAsync(window: targetWindow) { [weak self] summaries in
            guard let self, !self.closed, self.historyRefreshGeneration == gen else { return }
            self.historySummaries = summaries
            self.reloadVisibleHistoryRows()
            if announce && self.viewMode == .history && !self.busy && !self.groupRefreshInFlight {
                self.status.stringValue = "长效优选榜（\(targetWindow.title)）：共 \(self.historyVisibleIndices.count) 个候选节点。"
            }
            self.updateControls()
        }
    }

    private func reloadVisibleHistoryRows() {
        reloadingVisibleRows = true
        defer { reloadingVisibleRows = false }
        let selectedIdentities = Set(resultTable.selectedRowIndexes.compactMap { rowIdx -> TelemetryIdentity? in
            guard historyVisibleIndices.indices.contains(rowIdx) else { return nil }
            return historySummaries[historyVisibleIndices[rowIdx]].identity
        })
        let validAll = Set(historySummaries.map(\.identity))
        historySelection = historySelection.intersection(validAll)
        historyVisibleIndices = multiVisibleHistoryIndices(
            historySummaries,
            query: historySearch.stringValue,
            selectedProfiles: selected,
            selectedOnly: historySelectedOnly,
            sortColumn: historySortColumn,
            sortAscending: historySortAscending,
            regionFilter: historyRegionFilter
        )
        if viewMode == .history {
            resultTable.reloadData()
            var restoredRows = IndexSet()
            for (visIdx, summaryIdx) in historyVisibleIndices.enumerated() {
                if selectedIdentities.contains(historySummaries[summaryIdx].identity) {
                    restoredRows.insert(visIdx)
                }
            }
            if !restoredRows.isEmpty {
                resultTable.selectRowIndexes(restoredRows, byExtendingSelection: false)
            } else {
                resultTable.deselectAll(nil)
            }
            let checkedVis = historyVisibleIndices.filter { historySelection.contains(historySummaries[$0].identity) }.count
            historyCountLabel.stringValue = checkedVis > 0 ? "已选 \(checkedVis) / \(historyVisibleIndices.count)" : "\(historyVisibleIndices.count) 候选"
            updateHistoryChampionCard()
        }
    }

    private func updateHistoryChampionCard() {
        let autopilotSuffix = (patrolSchedule.isArmed && patrolAutoSwitch.state == .on) ? " · 自动托管中" : ""
        champTagLabel?.stringValue = "长效优选 · \(historyWindow.title)" + autopilotSuffix
        let canSwitchAction = !busy && !groupRefreshInFlight && !switchOutcomeUnknown
        func styleHistoryPill(_ text: String, style: MultiClearGlassStyle, ink: NSColor) {
            champReadyLabel.stringValue = text
            champReadyLabel.textColor = ink
            champReadyPillSurface.style = style
        }
        guard let hero = heroHistorySummary() else {
            champQuickSwitchButton.isHidden = true
            champRetestButton.isHidden = true
            champSparkline.isHidden = true
            champScoreLabel.stringValue = "—"
            champNodeLabel.stringValue = "暂无长效历史数据"
            champSubLabel.stringValue = "运行测速或智能巡检后自动积累"
            champSubLabel.toolTip = nil
            champSpeedLabel.stringValue = "—"
            champSpeedLabel.textColor = MultiPalette.faint
            champSpeedUnitLabel.stringValue = "MiB/s"
            champMetaLabel.stringValue = "典型延迟 —  ·  可用率 —  ·  样本 —"
            champTelemetryStrip.items = [
                .init(title: "典型延迟", value: "—", valueColor: MultiPalette.faint),
                .init(title: "可用率", value: "—", valueColor: MultiPalette.faint),
                .init(title: "样本", value: "—", valueColor: MultiPalette.faint)
            ]
            styleHistoryPill("● 归档等待中", style: .clearSecondary, ink: MultiPalette.muted)
            return
        }
        let canResolve = canResolveRegistryOption(for: hero)
        let isActiveClashRoute = (activeClashNodeIdentity() == MultiIdentity(profile: hero.identity.profile, node: hero.nodeName))
        let activeTag = isActiveClashRoute ? "  ·  使用中" : ""
        champQuickSwitchButton.isHidden = !canResolve
        if isActiveClashRoute {
            champQuickSwitchButton.title = "已在使用"
            champQuickSwitchButton.symbolName = "checkmark"
            champQuickSwitchButton.glassStyle = .clearSubtle
            champQuickSwitchButton.isEnabled = false
        } else {
            champQuickSwitchButton.title = "切换最优"
            champQuickSwitchButton.symbolName = "bolt.fill"
            champQuickSwitchButton.glassStyle = .darkEmeraldPill
            champQuickSwitchButton.isEnabled = canSwitchAction && canResolve
        }
        champRetestButton.isHidden = !canResolve
        champRetestButton.isEnabled = !busy && !groupRefreshInFlight && canResolve
        champSparkline.isHidden = true
        champScoreLabel.stringValue = String(format: "%.1f", hero.longTermScore)
        champNodeLabel.stringValue = multiDisplayNodeName(hero.nodeName)
        champNodeLabel.toolTip = hero.nodeName
        let availPct = Int(round(hero.availabilityRate * 100))
        let shortHeroSub = compactProfileName(forProfileID: hero.identity.profile, fallbackName: hero.profileName, fallbackUID: hero.profileUID)
        champSubLabel.stringValue = "订阅：\(shortHeroSub)\(activeTag)"
        champSubLabel.toolTip = displayProfileName(for: hero)
        champSpeedLabel.stringValue = hero.successCount > 0 ? String(format: "%.2f", hero.weightedMedianSpeedBytesPerSecond / 1_048_576) : "—"
        champSpeedLabel.textColor = hero.successCount > 0 ? MultiPalette.accent : MultiPalette.faint
        champSpeedUnitLabel.stringValue = "MiB/s"
        let latText = hero.successCount > 0 ? String(format: "%.0f ms", hero.weightedMedianLatencyMs) : "—"
        champMetaLabel.stringValue = "典型延迟 \(latText)  ·  基础 \(String(format: "%.1f", hero.baseScore))  ·  健康扣分 -\(String(format: "%.1f", hero.healthPenalty))"
        let availColor: NSColor = hero.availabilityRate < 0.5 ? MultiPalette.danger : (hero.availabilityRate < 0.85 ? MultiPalette.warning : MultiPalette.success)
        let thirdItem: MultiTelemetryStripView.Item = hero.healthPenalty > 0
            ? .init(title: "健康扣分", value: String(format: "-%.1f", hero.healthPenalty), valueColor: MultiPalette.danger)
            : .init(title: "样本", value: "\(hero.successCount)/\(hero.totalCount)", valueColor: MultiPalette.text)
        let heroLatColor: NSColor = hero.successCount == 0
            ? MultiPalette.faint
            : (hero.weightedMedianLatencyMs <= 80 ? MultiPalette.success : (hero.weightedMedianLatencyMs >= 260 ? MultiPalette.warning : MultiPalette.text))
        champTelemetryStrip.items = [
            .init(title: "典型延迟", value: latText, valueColor: heroLatColor),
            .init(title: "可用率", value: "\(availPct)%", valueColor: availColor),
            thirdItem
        ]
        if hero.healthPenalty > 0 {
            styleHistoryPill(String(format: "● 活跃异常 -%.0f", hero.healthPenalty), style: .clearDanger, ink: MultiPalette.danger)
        } else if isActiveClashRoute {
            styleHistoryPill("● 当前使用中", style: .darkEmeraldPill, ink: MultiPalette.success)
        } else if hero.isQualified {
            styleHistoryPill("● 长期主力候选", style: .darkEmeraldPill, ink: MultiPalette.success)
        } else {
            styleHistoryPill("● 样本累积 (\(hero.successCount)/3)", style: .clearSecondary, ink: MultiPalette.muted)
        }
    }

    private func historyTableCell(columnId: String, row: Int, summary: TelemetryNodeSummary) -> NSView? {
        if columnId == "check" {
            let check = MultiNodeCheckbox(checkboxWithTitle: "", target: self, action: #selector(toggleHistoryNode(_:)))
            check.imagePosition = .imageOnly
            check.alignment = .center
            check.telemetryIdentity = summary.identity
            check.state = historySelection.contains(summary.identity) ? .on : .off
            check.isEnabled = !busy
            check.toolTip = "勾选参与批量复测、同步到实时队列或导出 TSV（也可按 ⌘/⇧ 多选后按空格勾选）"
            return check
        }
        if columnId == "type" {
            let typeText = summary.nodeType.isEmpty ? "—" : summary.nodeType.uppercased()
            if typeText == "—" {
                let f = label("—", size: 12, color: MultiPalette.faint, monospacedDigits: true)
                return centeredCell(f, align: .center)
            }
            return badgeCell(typeText, textColor: MultiPalette.muted, fillColor: MultiPalette.elevated,
                             font: .monospacedSystemFont(ofSize: 9.5, weight: .semibold), align: .center)
        }
        if columnId == "speed" {
            if summary.successCount > 0 {
                let cell = MultiSpeedBarCellView()
                let mib = summary.weightedMedianSpeedBytesPerSecond / 1_048_576
                let maxMiB = max(20.0, (historySummaries.map(\.weightedMedianSpeedBytesPerSecond).max() ?? 20_971_520) / 1_048_576)
                let isTop = (row == 0 && historySortColumn == nil && summary.longTermScore > 0)
                cell.configure(text: String(format: "%.2f MiB/s", mib), fraction: CGFloat(mib / maxMiB), isTesting: false, isTopRoute: isTop)
                cell.toolTip = String(format: "加权中位吞吐 %.2f MiB/s", mib)
                return cell
            }
            let f = label("—", size: 12, color: MultiPalette.faint, monospacedDigits: true)
            return centeredCell(f, align: .right)
        }
        if columnId == "score" {
            let isTop = (row == 0 && historySortColumn == nil && summary.longTermScore > 0)
            let scoreBase = String(format: "%.1f", summary.longTermScore)
            let display: String
            let tint: NSColor
            if summary.healthPenalty > 0 {
                display = String(format: "%@ -%.0f", scoreBase, summary.healthPenalty)
                tint = MultiPalette.warning
            } else if isTop {
                display = "★ \(scoreBase)"
                tint = MultiPalette.accent
            } else if !summary.isQualified {
                display = scoreBase
                tint = MultiPalette.muted
            } else {
                display = scoreBase
                tint = MultiPalette.text
            }
            let cell = badgeCell(display, textColor: tint, fillColor: .clear,
                                 font: .monospacedDigitSystemFont(ofSize: 11, weight: .semibold), align: .right)
            cell.toolTip = String(format: "长效分 %.1f（基础 %.1f · 中位 %.1f · P20 %.1f · 扣分 -%.1f）",
                                  summary.longTermScore, summary.baseScore, summary.weightedMedianScore,
                                  summary.weightedP20Score, summary.healthPenalty)
            return cell
        }

        let text: String
        let align: NSTextAlignment
        let color: NSColor
        var font: NSFont = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        switch columnId {
        case "rank":
            let isTopRank = (row == 0 && historySortColumn == nil && summary.longTermScore > 0)
            text = "\(row + 1)"
            align = .center
            color = isTopRank ? MultiPalette.accent : MultiPalette.muted
            if isTopRank { font = .monospacedDigitSystemFont(ofSize: 12, weight: .bold) }
        case "profile":
            text = compactProfileName(forProfileID: summary.identity.profile, fallbackName: summary.profileName, fallbackUID: summary.profileUID)
            align = .left
            color = MultiPalette.muted
            font = .systemFont(ofSize: 12, weight: .regular)
        case "node":
            let isActive = (activeClashNodeIdentity() == MultiIdentity(profile: summary.identity.profile, node: summary.nodeName))
            let tier: (text: String, textColor: NSColor, fillColor: NSColor)
            let tierTip: String
            if summary.healthPenalty > 0 {
                tier = ("扣分", MultiPalette.danger, MultiPalette.elevated)
                tierTip = String(format: "活跃健康异常：连续异常权重 %.1f，当前扣分 -%.1f", summary.activeFailureStreak, summary.healthPenalty)
            } else if summary.isQualified {
                tier = ("主力", MultiPalette.success, MultiPalette.successSurface)
                tierTip = "已满足 ≥3 次成功且可用率 ≥50% 主力资格"
            } else {
                tier = ("待验", MultiPalette.muted, MultiPalette.elevated)
                tierTip = "有效样本不足 3 次或可用率低于 50%"
            }
            let tip = isActive ? "\(summary.nodeName)（当前使用中 · \(tierTip)）" : "\(summary.nodeName)（\(tierTip)）"
            return nodeNameCell(summary.nodeName, isCurrentActive: isActive, toolTip: tip, tierBadge: tier)
        case "latency":
            text = summary.successCount > 0 ? String(format: "%.1f ms", summary.weightedMedianLatencyMs) : "—"
            align = .right
            if summary.successCount == 0 {
                color = MultiPalette.faint
            } else if summary.weightedMedianLatencyMs <= 80 {
                color = MultiPalette.success
            } else if summary.weightedMedianLatencyMs >= 260 {
                color = MultiPalette.warning
            } else {
                color = MultiPalette.text
            }
        case "failure":
            text = String(format: "%.0f%%", summary.availabilityRate * 100)
            align = .right
            if summary.availabilityRate < 0.5 { color = MultiPalette.danger }
            else if summary.availabilityRate < 0.85 { color = MultiPalette.warning }
            else { color = MultiPalette.text }
        case "jitter":
            text = "\(summary.successCount)/\(summary.totalCount)"
            align = .right
            color = MultiPalette.muted
        default:
            text = "—"
            align = .left
            color = MultiPalette.faint
        }
        let field = NSTextField(labelWithString: text)
        field.font = font
        field.textColor = color
        if columnId == "profile" {
            field.toolTip = displayProfileName(for: summary)
        } else if columnId == "node", summary.healthPenalty > 0 {
            field.toolTip = String(format: "活跃健康异常：连续异常扣分 -%.1f", summary.healthPenalty)
        } else if columnId == "jitter" {
            let agoMin = max(0, Int((Date().timeIntervalSince1970 - summary.lastTestedAt) / 60))
            field.toolTip = "成功 \(summary.successCount) / 总计 \(summary.totalCount) 次 · 最近实测约 \(agoMin) 分钟前"
        }
        return centeredCell(field, align: align)
    }

    private func resolveProfileSnapshotForHistory(_ summary: TelemetryNodeSummary, completion: @escaping (MultiProfileSnapshot?) -> Void) {
        if let existing = selectionPreview?.profiles.first(where: { $0.option.id == summary.identity.profile }),
           existing.names.contains(where: { multiBytesEqual($0, summary.nodeName) }) {
            completion(existing)
            return
        }
        guard let option = registry.first(where: { $0.id == summary.identity.profile }) else {
            completion(nil)
            return
        }
        let root = self.root, reg = self.registry
        let previewOpts = MultiBatchOptions(downloadBytes: 256 * 1024, streams: 2, latencyTimeout: "3s", downloadTimeout: "3s")
        DispatchQueue.global(qos: .userInitiated).async {
            let batch = try? multiPrepare(root: root, registry: reg, selected: [option.id], options: previewOpts, parallel: 1, previewOnly: true)
            let snap = batch?.profiles.first(where: { $0.option.id == option.id && $0.names.contains(where: { multiBytesEqual($0, summary.nodeName) }) })
            DispatchQueue.main.async {
                completion(snap)
            }
        }
    }

    private func switchHistorySummary(_ summary: TelemetryNodeSummary) {
        guard !busy, !groupRefreshInFlight, !closed, !switchOutcomeUnknown else { return }
        resolveProfileSnapshotForHistory(summary) { [weak self] profile in
            guard let self, !self.closed, !self.busy, !self.groupRefreshInFlight else { return }
            guard let profile else {
                self.status.stringValue = "历史节点 ‘\(summary.nodeName)’ 在当前订阅配置中不可用，请刷新配置。"
                return
            }
            self.manualSwitchDisarmedSchedule = false
            self.beginManualSwitch(MultiPickerChoice(profile: profile, node: summary.nodeName))
        }
    }

    private func retestHistorySummary(_ summary: TelemetryNodeSummary) {
        guard !busy, !groupRefreshInFlight, !closed,
              let sizeIndex = sizeValues.firstIndex(of: 20 * 1_048_576) else { return }
        if let profile = selectionPreview?.profiles.first(where: { $0.option.id == summary.identity.profile }),
           profile.names.contains(where: { multiBytesEqual($0, summary.nodeName) }) {
            let targetID = MultiIdentity(profile: profile.option.id, node: summary.nodeName)
            setViewMode(.live, announce: false)
            disarm(); pendingWinner = nil; pendingManual = nil; funnelStage = 0; funnelPromotedSelection = nil
            nodeSelection = [targetID]
            parallelBox.stringValue = "1"; modePopup.selectItem(at: 1); sizePopup.selectItem(at: sizeIndex)
            currentRunSource = .retest
            reloadVisibleRows(preserving: targetID); updateControls()
            startManual(champRetestButton)
            return
        }
        guard let option = registry.first(where: { $0.id == summary.identity.profile }) else {
            status.stringValue = "节点 ‘\(summary.nodeName)’ 所属订阅已不存在，无法复测。"
            return
        }
        selected.insert(option.id)
        setViewMode(.live, announce: false)
        cancelled = false; busy = true; updateControls()
        status.stringValue = "正在载入 ‘\(option.name)’ 准备 20MiB 复测…"
        let root = self.root, reg = self.registry, sel = self.selected
        let opts = MultiBatchOptions(downloadBytes: 256 * 1024, streams: 2, latencyTimeout: "3s", downloadTimeout: "3s")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let batch = try? multiPrepare(root: root, registry: reg, selected: sel, options: opts, parallel: 1, previewOnly: true)
            DispatchQueue.main.async {
                guard let self, !self.closed else { return }
                self.busy = false
                guard !self.cancelled, let batch,
                      let profile = batch.profiles.first(where: { $0.option.id == option.id }),
                      profile.names.contains(where: { multiBytesEqual($0, summary.nodeName) }) else {
                    self.status.stringValue = "无法载入订阅节点进行复测。"
                    self.updateControls()
                    return
                }
                let targetID = MultiIdentity(profile: profile.option.id, node: summary.nodeName)
                self.selectionPreview = batch
                self.rows = multiPreviewRows(batch)
                self.nodeSelection = [targetID]
                self.parallelBox.stringValue = "1"; self.modePopup.selectItem(at: 1); self.sizePopup.selectItem(at: sizeIndex)
                self.currentRunSource = .retest
                self.reloadVisibleRows(preserving: targetID)
                self.updateControls()
                self.startManual(self.champRetestButton)
            }
        }
    }

    private enum MultiHistoryBatchMode {
        case standard, load20M, funnel, syncOnly
    }
    private func launchHistoryBatch(_ summaries: [TelemetryNodeSummary], mode: MultiHistoryBatchMode) {
        guard !busy, !groupRefreshInFlight, !closed else { return }
        let resolvable = summaries.filter { canResolveRegistryOption(for: $0) }
        guard !resolvable.isEmpty else {
            status.stringValue = "所选长效节点所属订阅已不存在，请刷新订阅配置。"
            return
        }
        let desiredIDs = Set(resolvable.map { MultiIdentity(profile: $0.identity.profile, node: $0.nodeName) })
        let neededProfiles = Set(resolvable.map { $0.identity.profile })
        let firstID = MultiIdentity(profile: resolvable[0].identity.profile, node: resolvable[0].nodeName)
        func applyAndExecute() {
            let available = Set(rows.map(\.identity))
            let matched = desiredIDs.intersection(available)
            guard !matched.isEmpty else {
                status.stringValue = "所选长效节点在当前订阅配置中已不存在，请刷新配置。"
                updateControls()
                return
            }
            nodeSearch.stringValue = ""
            statusFilter = .all
            setViewMode(.live, announce: false)
            disarm(); pendingWinner = nil; pendingManual = nil; funnelStage = 0; funnelPromotedSelection = nil
            nodeSelection = matched
            reloadVisibleRows(preserving: firstID)
            if let visIdx = visibleRows.firstIndex(where: { rows[$0].identity == firstID }) {
                resultTable.selectRowIndexes(IndexSet(integer: visIdx), byExtendingSelection: false)
                resultTable.scrollRowToVisible(visIdx)
            }
            updateControls()
            switch mode {
            case .syncOnly:
                status.stringValue = "已将 \(matched.count) 个长效节点同步勾选到实时测速队列。"
            case .standard:
                startManual(startButton)
            case .load20M:
                startLoadTest(loadTestButton)
            case .funnel:
                startFunnelTest(funnelButton)
            }
        }
        let previewHasAll = selectionPreview != nil && desiredIDs.isSubset(of: Set(rows.map(\.identity)))
        if previewHasAll {
            applyAndExecute()
            return
        }
        for pid in neededProfiles { selected.insert(pid) }
        setViewMode(.live, announce: false)
        cancelled = false; busy = true; updateControls()
        status.stringValue = "正在载入已选长效节点所属的 \(neededProfiles.count) 个订阅…"
        let root = self.root, reg = self.registry, sel = self.selected
        let opts = MultiBatchOptions(downloadBytes: 256 * 1024, streams: 2, latencyTimeout: "3s", downloadTimeout: "3s")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let batch = try? multiPrepare(root: root, registry: reg, selected: sel, options: opts, parallel: 1, previewOnly: true)
            DispatchQueue.main.async {
                guard let self, !self.closed else { return }
                self.busy = false
                guard !self.cancelled, let batch else {
                    self.status.stringValue = "无法载入所选长效节点所属订阅，请刷新后重试。"
                    self.updateControls()
                    return
                }
                self.selectionPreview = batch
                self.rows = multiPreviewRows(batch)
                applyAndExecute()
            }
        }
    }

    @objc private func patrolQuotaChanged(_ sender: Any?) {
#if !MULTI_UI_TEST
        saveErgonomicPreferences()
#endif
        guard !busy else { return }
        if patrolSchedule.isArmed {
            disarmPatrol("巡检日配额已修改，已停止当前巡检；请重新开启。")
        }
        cachedPatrolBytesToday = telemetryStore.patrolBytesUsedToday()
        updateControls()
    }

    @objc private func patrolAutoSwitchChanged(_ sender: Any?) {
#if !MULTI_UI_TEST
        saveErgonomicPreferences()
#endif
        guard !busy else { return }
        if patrolAutoSwitch.state == .on {
            status.stringValue = selectedGroupCapture() != nil
                ? "已开启巡检自动切优与断线秒切（领先 ≥5 分且满 15 分钟冷却自动切优，活跃节点连败 2 次验活后秒切）。"
                : "已勾选巡检自动切优；请先在主界面选择策略组以启用自动切换与断线秒切。"
        } else {
            status.stringValue = "已关闭巡检自动切优，巡检仅测速归档不自动切换。"
        }
        updateControls()
    }

    @objc private func togglePatrol(_ sender: Any?) {
        guard !closed else { return }
        if patrolSchedule.isArmed {
            disarmPatrol("智能巡检已停止。")
            updateControls()
            return
        }
        guard !busy, !groupRefreshInFlight, let preview = selectionPreview, !rows.isEmpty else { return }
        if schedule.isArmed {
            disarm("已切换为智能巡检，全量定时测速已停止。")
        }
        cancelled = false; busy = true; updateControls()
        let root = self.root
        let interval = currentPatrolIntervalSeconds
        let quotaMiB = currentPatrolQuotaBytes / 1_048_576
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let valid = (try? multiRevalidate(root: root, batch: preview)) != nil
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.closed else { return }
                self.busy = false
                guard valid, !self.cancelled,
                      (try? self.patrolSchedule.arm(interval: interval, now: TestSchedule.monotonicNow())) != nil else {
                    self.disarmPatrol()
                    self.updateControls()
                    self.status.stringValue = "订阅快照已变化或巡检参数无效，未开启巡检。"
                    return
                }
                self.patrolArmedBatch = preview
                self.cachedPatrolBytesToday = self.telemetryStore.patrolBytesUsedToday()
                self.patrolButton.title = "停止巡检"
                let intervalMin = Int(interval / 60)
                let batchCap = self.currentPatrolMaxPerTick
                let autoNote = self.patrolAutoSwitch.state == .on
                    ? "已开启防抖切优与断线秒切"
                    : "不改节点勾选、不自动切换"
                self.status.stringValue = "智能巡检已开启：每 \(intervalMin) 分钟最多抽测 \(batchCap) 节点（1MiB/2流，日配额 \(quotaMiB) MiB，晚高峰预留 25%，\(autoNote)）。"
                self.updateControls()
            }
        }
    }

    private func pollPatrolSchedule() {
        guard !closed else { return }
        if !Calendar.current.isDateInToday(cachedPatrolQuotaDay) {
            cachedPatrolQuotaDay = Calendar.current.startOfDay(for: Date())
            cachedPatrolBytesToday = telemetryStore.patrolBytesUsedToday()
            if patrolLastSummaryText == "今日配额已满" || patrolLastSummaryText == "晚高峰配额预留中" {
                patrolLastSummaryText = ""
            }
            updatePatrolStatusText()
        }
        switch patrolSchedule.pollDue(now: TestSchedule.monotonicNow(), externalBusy: busy || groupRefreshInFlight) {
        case .started(let token):
            guard let armedPreview = patrolArmedBatch else {
                disarmPatrol()
                _ = patrolSchedule.finishRun(token, now: TestSchedule.monotonicNow())
                updateControls()
                return
            }
            var candidates: [TelemetryIdentity] = []
            for p in armedPreview.profiles {
                for name in p.names where multiAutomaticNodeIsCandidate(name) {
                    candidates.append(TelemetryIdentity(profile: p.option.id, nodeName: name))
                }
            }
            guard !candidates.isEmpty else {
                disarmPatrol()
                _ = patrolSchedule.finishRun(token, now: TestSchedule.monotonicNow())
                status.stringValue = "没有可巡检的节点，智能巡检已停止。"
                updateControls()
                return
            }
            activeRunKind = .patrol
            currentRunSource = .patrol
            cancelled = false; runFailure = false; runScheduled = true; runCapture = nil
            runSwitchRequested = false
            pendingWinner = nil; pendingManual = nil
            activeToken = token; busy = true; updateControls()
            status.stringValue = "智能巡检到期，正在挑选守擂与探索节点…"
            let quotaBytes = currentPatrolQuotaBytes
            let batchCap = currentPatrolMaxPerTick
            let root = self.root
            telemetryStore.selectPatrolPlanAsync(candidates: candidates, dailyQuotaBytes: quotaBytes, perNodeBytes: 1_048_576, maxPerTick: batchCap, reservePeakRatio: 0.25, overnightThrottle: true) { [weak self] plan in
                guard let self, !self.closed else { return }
                guard self.allowed(token, scheduled: true) else {
                    self.abort(token, "智能巡检已停止。")
                    return
                }
                self.cachedPatrolBytesToday = max(0, quotaBytes - plan.remainingQuotaBytes)
                self.cachedPatrolQuotaDay = Calendar.current.startOfDay(for: Date())
                guard !plan.identities.isEmpty else {
                    if plan.deferredForPeakQuota {
                        let reserveMiB = max(1, plan.peakReservedBytes / 1_048_576)
                        self.patrolLastSummaryText = "晚高峰配额预留中"
                        self.abort(token, "白天巡检预算已达上限，已为 20:00 晚高峰保留 \(reserveMiB) MiB，到点自动恢复。")
                    } else if plan.remainingQuotaBytes < 1_048_576 {
                        self.patrolLastSummaryText = "今日配额已满"
                        self.abort(token, "今日智能巡检配额已用完（\(quotaBytes / 1_048_576) MiB/天），明日自动恢复。")
                    } else if plan.skippedCooldownCount > 0 || plan.skippedBackoffCount > 0 {
                        self.patrolLastSummaryText = "冷却/退避等待中"
                        self.abort(token, "本轮巡检跳过：\(plan.skippedCooldownCount) 个节点近期已测在冷却期、\(plan.skippedBackoffCount) 个连续失败节点在退避期，稍后自动复查。")
                    } else {
                        self.patrolLastSummaryText = "暂无待巡检节点"
                        self.abort(token, "当前没有待巡检的节点。")
                    }
                    return
                }
                let nodeSet = Set(plan.identities.map { MultiIdentity(profile: $0.profile, node: $0.node) })
                let selectedProfiles = Set(armedPreview.profiles.map(\.option.id))
                let inheritedServerURL = self.chosenOptions()?.0.serverURL ?? armedPreview.options.serverURL
                let patrolOptions = MultiBatchOptions(downloadBytes: 1_048_576, streams: 2, latencyTimeout: "3s", downloadTimeout: "3s", serverURL: inheritedServerURL)
                let patrolParallel = min(2, max(1, nodeSet.count))
                DispatchQueue.global(qos: .userInitiated).async {
                    let prepared = try? multiPrepare(root: root, registry: armedPreview.registry, selected: selectedProfiles,
                                                     options: patrolOptions, parallel: patrolParallel, nodeSelection: nodeSet)
                    let valid = prepared.map { multiSameSnapshots(armedPreview, $0) } ?? false
                    DispatchQueue.main.async {
                        guard !self.closed, self.activeToken == token else { return }
                        guard self.allowed(token, scheduled: true), valid, let patrolBatch = prepared else {
                            self.disarmPatrol()
                            self.abort(token, "订阅快照已变化，智能巡检已停止。")
                            return
                        }
                        self.status.stringValue = "智能巡检：守擂 \(plan.defenderCount) + 探索 \(plan.explorerCount)（1MiB/2流）…"
                        self.launch(patrolBatch, token: token)
                    }
                }
            }
        case .skippedBusy:
            patrolLastSummaryText = "已有测速运行，本次巡检跳过"
            updatePatrolStatusText()
        case .invalidTime:
            disarmPatrol("智能巡检时钟异常，已停止。")
            updateControls()
        default:
            break
        }
    }

    private func tickPassiveHealthProbe() {
        guard !closed, !busy, !groupRefreshInFlight, !healthProbeInFlight,
              let capture = selectedGroupCapture() else { return }
        healthProbeInFlight = true
        let controller = ClashController(settings: ControllerSettings(socket: capture.controller.path, secret: ""))
        controller.group(capture.groupName) { [weak self] groupResult in
            guard let self, !self.closed else { return }
            guard case .success(let liveGroup) = groupResult,
                  multiBytesEqual(liveGroup.name, capture.groupName),
                  capture.profile.names.contains(where: { multiBytesEqual($0, liveGroup.now) }) else {
                self.healthProbeInFlight = false
                if case .success(let liveGroup) = groupResult {
                    self.healthProbeStatusText = "● 非节点(\(liveGroup.now))"
                    self.healthProbeStatusColor = MultiPalette.muted
                    self.updatePatrolStatusText()
                }
                return
            }
            let activeNode = liveGroup.now
            let profileUID = capture.profile.option.uid
            let groupName = liveGroup.name
            controller.probeNodeDelay(node: activeNode, timeoutMs: 3500) { [weak self] probeResult in
                guard let self, !self.closed else { return }
                self.healthProbeInFlight = false
                let nowTs = Date().timeIntervalSince1970
                switch probeResult {
                case .success(let delayMs):
                    let event = TelemetryHealthEvent(timestamp: nowTs, profileUID: profileUID, nodeName: activeNode,
                                                     groupName: groupName, ok: true, delayMilliseconds: delayMs, failureKind: nil)
                    self.telemetryStore.recordHealthEventAsync(event) { [weak self] in
                        guard let self, !self.closed else { return }
                        self.lastHealthDelayMs = delayMs
                        self.healthProbeStatusText = "● 活跃正常 \(Int(round(delayMs)))ms"
                        self.healthProbeStatusColor = MultiPalette.success
                        self.updatePatrolStatusText()
                        self.updateChampionCard()
                        if self.viewMode == .history { self.refreshHistoryLeaderboard() }
                    }
                case .failure(.unexpectedHTTPStatus), .failure(.invalidResponse):
                    let event = TelemetryHealthEvent(timestamp: nowTs, profileUID: profileUID, nodeName: activeNode,
                                                     groupName: groupName, ok: false, delayMilliseconds: nil, failureKind: "probe_failed")
                    self.telemetryStore.recordHealthEventAsync(event) { [weak self] in
                        guard let self, !self.closed else { return }
                        let state = self.telemetryStore.healthState(for: TelemetryIdentity(profileUID: profileUID, nodeName: activeNode))
                        if state.penalty > 0 {
                            self.healthProbeStatusText = String(format: "● 活跃异常 -%.0f分", state.penalty)
                            self.healthProbeStatusColor = MultiPalette.danger
                        } else {
                            self.healthProbeStatusText = "● 活跃探测超时(1次)"
                            self.healthProbeStatusColor = MultiPalette.warning
                        }
                        self.updatePatrolStatusText()
                        if self.viewMode == .history { self.refreshHistoryLeaderboard() }
                        if state.penalty > 0 && self.patrolSchedule.isArmed && self.patrolAutoSwitch.state == .on &&
                           !self.switchOutcomeUnknown && !self.failoverInFlight && !self.busy && !self.groupRefreshInFlight {
                            self.triggerActiveFailover(failingNode: activeNode, capture: capture, liveGroup: liveGroup)
                        }
                    }
                case .failure(.transportError), .failure(.invalidSettings), .failure(.invalidNode),
                     .failure(.invalidGroupName), .failure(.notSelector), .failure(.nodeNotMember),
                     .failure(.currentChanged), .failure(.environmentChanged):
                    self.healthProbeStatusText = "● 控制器未连通"
                    self.healthProbeStatusColor = MultiPalette.muted
                    self.updatePatrolStatusText()
                }
            }
        }
    }
    private func resolveAutopilotProfile(for identity: TelemetryIdentity) -> (MultiProfileSnapshot, String)? {
        let profiles = patrolArmedBatch?.profiles ?? selectionPreview?.profiles ?? []
        guard let profile = profiles.first(where: { $0.option.id == identity.profile }),
              let nodeName = String(data: identity.node, encoding: .utf8),
              profile.names.contains(where: { multiBytesEqual($0, nodeName) }) else { return nil }
        return (profile, nodeName)
    }

    private func evaluatePatrolAutoSwitchAfterTick() {
        guard !closed, !busy, !groupRefreshInFlight, !switchOutcomeUnknown,
              patrolSchedule.isArmed, patrolAutoSwitch.state == .on else { return }
        guard let capture = selectedGroupCapture() else {
            patrolLastSummaryText = "未选策略组（仅记分）"
            updatePatrolStatusText()
            return
        }
        let controller = ClashController(settings: ControllerSettings(socket: capture.controller.path, secret: ""))
        controller.group(capture.groupName) { [weak self] groupResult in
            guard let self, !self.closed, !self.busy, !self.groupRefreshInFlight,
                  self.patrolSchedule.isArmed, self.patrolAutoSwitch.state == .on,
                  !self.switchOutcomeUnknown else { return }
            guard case .success(let liveGroup) = groupResult,
                  multiBytesEqual(liveGroup.name, capture.groupName) else {
                self.patrolLastSummaryText = "控制器暂不可达（已跳过切换）"
                self.updatePatrolStatusText()
                return
            }
            let currentID: TelemetryIdentity? = capture.profile.names.contains(where: { multiBytesEqual($0, liveGroup.now) })
                ? TelemetryIdentity(profile: capture.profile.option.id, nodeName: liveGroup.now)
                : nil
            var available = Set<TelemetryIdentity>()
            for member in liveGroup.all where multiAutomaticNodeIsCandidate(member) &&
                capture.profile.names.contains(where: { multiBytesEqual($0, member) }) {
                available.insert(TelemetryIdentity(profile: capture.profile.option.id, nodeName: member))
            }
#if !MULTI_UI_TEST
            let allProfiles = self.patrolArmedBatch?.profiles ?? self.selectionPreview?.profiles ?? []
            for p in allProfiles where p.option.id != capture.profile.option.id {
                for name in p.names where multiAutomaticNodeIsCandidate(name) {
                    available.insert(TelemetryIdentity(profile: p.option.id, nodeName: name))
                }
            }
#endif
            let nowEpoch = Date().timeIntervalSince1970
            let decision = self.telemetryStore.evaluatePatrolAutoSwitch(
                availableIdentities: available,
                currentIdentity: currentID,
                lastSwitchAt: self.lastAutopilotSwitchAt,
                now: nowEpoch
            )
            switch decision {
            case .switchTo(let candidate, let score, _, let reason):
                guard let (_, nodeName) = self.resolveAutopilotProfile(for: candidate) else { return }
                let msg: String
                switch reason {
                case .betterLeader(let margin):
                    msg = String(format: "巡检托管已自动切优：%@（长效 %.1f 分，领先 +%.1f 分）", nodeName, score, margin)
                case .currentDegraded:
                    msg = String(format: "当前节点已退化，巡检托管已切至：%@（长效 %.1f 分）", nodeName, score)
                case .currentUnscored:
                    msg = String(format: "巡检托管已自动切至优选节点：%@（长效 %.1f 分）", nodeName, score)
                }
                self.executeAutopilotSwitch(target: candidate, groupName: capture.groupName, reasonSummary: msg, isFailover: false)
            case .hold(let reason, _, _, _):
                switch reason {
                case .alreadyBest:
                    self.patrolLastSummaryText = "当前已是最优"
                case .withinMargin(let delta, _):
                    self.patrolLastSummaryText = String(format: "仅领先 +%.1f 分，防抖保持", max(0.0, delta))
                case .inCooldown(let remaining):
                    let mins = max(1, Int(ceil(remaining / 60.0)))
                    self.patrolLastSummaryText = "切换冷却中（剩 \(mins) 分钟）"
                case .noQualifiedCandidate:
                    self.patrolLastSummaryText = "样本积累中"
                }
                self.updatePatrolStatusText()
            }
        }
    }

    private func triggerActiveFailover(failingNode: String, capture: MultiSwitchCapture, liveGroup: ProxyGroup) {
        guard !closed, !failoverInFlight, !busy, !groupRefreshInFlight, !switchOutcomeUnknown,
              patrolSchedule.isArmed, patrolAutoSwitch.state == .on else { return }
        let failingID = TelemetryIdentity(profile: capture.profile.option.id, nodeName: failingNode)
        let sameProfileCandidates: [TelemetryIdentity] = liveGroup.all.compactMap { member in
            guard multiAutomaticNodeIsCandidate(member),
                  capture.profile.names.contains(where: { multiBytesEqual($0, member) }) else { return nil }
            return TelemetryIdentity(profile: capture.profile.option.id, nodeName: member)
        }
        var crossProfileCandidates: [TelemetryIdentity] = []
#if !MULTI_UI_TEST
        let allProfiles = patrolArmedBatch?.profiles ?? selectionPreview?.profiles ?? []
        for p in allProfiles where p.option.id != capture.profile.option.id {
            for name in p.names where multiAutomaticNodeIsCandidate(name) {
                crossProfileCandidates.append(TelemetryIdentity(profile: p.option.id, nodeName: name))
            }
        }
#endif
        var liveScores: [TelemetryIdentity: Double] = [:]
        for row in rows {
            if let sc = row.eligibleScore {
                liveScores[TelemetryIdentity(profile: row.identity.profile, node: row.identity.node)] = sc
            }
        }
        let nowEpoch = Date().timeIntervalSince1970
        let candidates = telemetryStore.selectFailoverCandidates(
            failingIdentity: failingID,
            sameProfileCandidates: sameProfileCandidates,
            crossProfileCandidates: crossProfileCandidates,
            liveScores: liveScores,
            lastFailoverAt: lastFailoverSwitchAt,
            now: nowEpoch
        )
        guard !candidates.isEmpty else { return }
        failoverInFlight = true
        let controller = ClashController(settings: ControllerSettings(socket: capture.controller.path, secret: ""))
        probeFailoverCandidates(
            candidates: candidates,
            index: 0,
            sameProfileProbedFailures: 0,
            failingNode: failingNode,
            capture: capture,
            controller: controller
        )
    }

    private func probeFailoverCandidates(
        candidates: [TelemetryIdentity],
        index: Int,
        sameProfileProbedFailures: Int,
        failingNode: String,
        capture: MultiSwitchCapture,
        controller: ClashController
    ) {
        guard !closed, patrolSchedule.isArmed, patrolAutoSwitch.state == .on,
              !switchOutcomeUnknown, !busy else {
            failoverInFlight = false
            return
        }
        guard candidates.indices.contains(index) else {
            failoverInFlight = false
            if sameProfileProbedFailures >= 2 {
                healthProbeStatusText = "● 备选均超时，疑似断网暂缓切换"
                healthProbeStatusColor = MultiPalette.warning
                autopilotEventLog.append(TelemetryAutopilotEvent(
                    timestamp: Date().timeIntervalSince1970,
                    kind: "offline_guard",
                    summary: "断网保护暂缓：原节点 \(failingNode) 与备选均超时",
                    nodeName: failingNode
                ))
                updatePatrolStatusText()
            }
            return
        }
        let candidate = candidates[index]
        guard let (_, nodeName) = resolveAutopilotProfile(for: candidate) else {
            probeFailoverCandidates(
                candidates: candidates, index: index + 1,
                sameProfileProbedFailures: sameProfileProbedFailures,
                failingNode: failingNode, capture: capture, controller: controller
            )
            return
        }
        if candidate.profile != capture.profile.option.id {
            // If >=2 same-profile backups already timed out, assume local internet is down.
            if sameProfileProbedFailures >= 2 {
                failoverInFlight = false
                healthProbeStatusText = "● 多节点超时，疑似本地断网暂缓秒切"
                healthProbeStatusColor = MultiPalette.warning
                autopilotEventLog.append(TelemetryAutopilotEvent(
                    timestamp: Date().timeIntervalSince1970,
                    kind: "offline_guard",
                    summary: "断网保护暂缓：同订阅备选连续超时，跳过跨订阅秒切",
                    nodeName: failingNode
                ))
                updatePatrolStatusText()
                return
            }
            failoverInFlight = false
            executeAutopilotSwitch(
                target: candidate,
                groupName: capture.groupName,
                reasonSummary: "活跃节点 ‘\(failingNode)’ 连续异常，已跨订阅秒切至 ‘\(nodeName)’。",
                isFailover: true
            )
            return
        }
        controller.probeNodeDelay(node: nodeName, timeoutMs: 2500) { [weak self] probeResult in
            guard let self, !self.closed else { return }
            switch probeResult {
            case .success(let delayMs):
                self.failoverInFlight = false
                let msg = "检测到 ‘\(failingNode)’ 异常，已自动秒切至 ‘\(nodeName)’（\(Int(round(delayMs)))ms）。"
                self.executeAutopilotSwitch(target: candidate, groupName: capture.groupName, reasonSummary: msg, isFailover: true)
            case .failure:
                self.probeFailoverCandidates(
                    candidates: candidates,
                    index: index + 1,
                    sameProfileProbedFailures: sameProfileProbedFailures + 1,
                    failingNode: failingNode,
                    capture: capture,
                    controller: controller
                )
            }
        }
    }

    private func executeAutopilotSwitch(target: TelemetryIdentity, groupName: String, reasonSummary: String, isFailover: Bool) {
        guard !closed, !busy, !groupRefreshInFlight, !switchOutcomeUnknown,
              patrolSchedule.isArmed, patrolAutoSwitch.state == .on else { return }
        guard let (profile, nodeName) = resolveAutopilotProfile(for: target) else { return }
#if !MULTI_UI_TEST
        if registry.first(where: { $0.isCurrent })?.id != profile.option.id {
            let nowEpoch = Date().timeIntervalSince1970
            lastAutopilotSwitchAt = nowEpoch
            if isFailover { lastFailoverSwitchAt = nowEpoch }
            autopilotEventLog.append(TelemetryAutopilotEvent(
                timestamp: nowEpoch,
                kind: isFailover ? "failover" : "switch",
                summary: reasonSummary,
                nodeName: nodeName
            ))
            pendingWinner = nil
            pendingManual = MultiPickerChoice(profile: profile, node: nodeName)
            status.stringValue = reasonSummary
            runtimeSwitchProfile(profile.option)
            return
        }
#endif
        guard let token = schedule.beginManualRun() else { return }
        cancelled = false; runScheduled = false; activeRunKind = .none; activeToken = token
        busy = true; updateControls()
        status.stringValue = isFailover ? "正在执行断线秒切自愈…" : "正在执行巡检自动切优…"
        let root = self.root
        DispatchQueue.global(qos: .userInitiated).async {
            let identity = multiProfileSnapshotMatches(root: root, profile: profile) ?
                multiWaitForLocalController(root: root) : nil
            DispatchQueue.main.async {
                guard self.activeToken == token else { return }
                guard self.allowed(token, scheduled: false), let identity = identity else {
                    self.abort(token, "巡检自动切换暂缓：本地控制器暂不可达，巡检继续运行。")
                    return
                }
                let coordinator = AssistedSwitchCoordinator(
                    root: root,
                    settings: ControllerSettings(socket: identity.path, secret: ""),
                    manualNodeName: nodeName,
                    profileUID: profile.option.uid,
                    profilePath: profile.option.path,
                    measuredYAML: profile.data
                )
                self.switchCoordinator = coordinator
                coordinator.prepare { preparation in
                    guard self.activeToken == token else { return }
                    guard self.allowed(token, scheduled: false) else {
                        self.abort(token, "操作已停止，未发起巡检切换。")
                        return
                    }
                    guard case .ready(let catalogue) = preparation else {
                        self.abort(token, "巡检自动切换暂缓：当前订阅快照暂不可验证，下轮继续。")
                        return
                    }
                    let matches = catalogue.groups.filter { multiBytesEqual($0.name, groupName) }
                    guard matches.count == 1,
                          matches[0].all.contains(where: { multiBytesEqual($0, nodeName) }) else {
                        self.abort(token, "巡检自动切换暂缓：策略组或成员已变化，下轮继续。")
                        return
                    }
                    let liveNow = matches[0].now
                    if multiBytesEqual(liveNow, nodeName) {
                        self.patrolLastSummaryText = "当前已是最优"
                        self.abort(token, "策略组本已选中 ‘\(nodeName)’，无需切换。")
                        return
                    }
                    DispatchQueue.global(qos: .userInitiated).async {
                        let same = multiLocalController(root: root) == identity
                        DispatchQueue.main.async {
                            guard self.activeToken == token else { return }
                            guard same, self.allowed(token, scheduled: false) else {
                                self.abort(token, "控制器已变化，本次巡检切换已跳过。")
                                return
                            }
                            if profile.names.contains(where: { multiBytesEqual($0, liveNow) }) {
                                self.lastUndoSwitchChoice = MultiPickerChoice(profile: profile, node: liveNow)
                                self.lastUndoTargetNodeName = nodeName
                            }
                            self.applying = true
                            let authorization = MultiSwitchAuthorization(); self.switchAuthorization = authorization
                            self.updateControls()
                            coordinator.apply(group: groupName, authorization: {
                                authorization.permits() && multiLocalController(root: root) == identity &&
                                    multiProfileSnapshotMatches(root: root, profile: profile) && authorization.permits()
                            }) { outcome in
                                guard self.activeToken == token else { return }
                                switch outcome {
                                case .switched:
                                    let nowEpoch = Date().timeIntervalSince1970
                                    self.lastAutopilotSwitchAt = nowEpoch
                                    if isFailover { self.lastFailoverSwitchAt = nowEpoch }
                                    self.autopilotEventLog.append(TelemetryAutopilotEvent(
                                        timestamp: nowEpoch,
                                        kind: isFailover ? "failover" : "switch",
                                        summary: reasonSummary,
                                        nodeName: nodeName
                                    ))
                                    self.dockConfirmedUntil = Date().addingTimeInterval(2.6)
                                    self.patrolLastSummaryText = isFailover ? "已秒切至 \(nodeName)" : "已切优至 \(nodeName)"
                                    self.abort(token, reasonSummary)
                                    self.refreshGroups(true)
                                case .confirmedNoOp:
                                    self.patrolLastSummaryText = "当前已是最优"
                                    self.abort(token, "策略组本已选择目标节点 ‘\(nodeName)’。")
                                    self.refreshGroups(true)
                                case .outcomeUnknown:
                                    self.lastUndoSwitchChoice = nil; self.lastUndoTargetNodeName = nil
                                    self.disarm(); self.disarmPatrol(); self.switchOutcomeUnknown = true
                                    self.pendingWinner = nil; self.pendingManual = nil
                                    self.autoSwitch.state = .off; self.patrolAutoSwitch.state = .off
                                    let errMsg = "切换结果未知：PUT 可能已发生。巡检托管已停止，本次运行不再尝试切换；请在 Verge 核对，切勿重试。"
                                    self.showWarning("切换结果未知", errMsg)
                                    self.abort(token, errMsg)
                                case .manualProfileRequired, .notAttempted:
                                    self.abort(token, "巡检自动切换暂缓（环境或策略组变化），巡检继续运行。")
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

#if !MULTI_UI_TEST
@main
struct MultiMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = MultiAppDelegate()
        app.delegate = delegate; app.setActivationPolicy(.regular); app.run()
        withExtendedLifetime(delegate) {}
    }
}
#endif
