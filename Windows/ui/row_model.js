"use strict";

// This module handles only the displayed catalogue; it never changes selections.
const RowModel = (() => {
  const columns = new Set(["name", "profile", "node_type", "state", "score", "speed", "latency", "jitter", "successes", "loss"]);
  const historyColumns = new Set([
    "rank", "name", "profile", "node_type", "long_term_score",
    "weighted_median_speed_bps", "weighted_median_latency_ms",
    "availability_rate", "total_count"
  ]);

  const isValid = row => (row.eligible && row.score != null) || (row.score == null && row.probe_alive === true);
  const isTesting = row => row.state === "等待" || row.state === "测速中" || row.state === "探活中" || Boolean(row.live);
  const isFailed = row => ["失败", "超时", "已停止", "配置已变更", "下载未完成", "初筛无效", "不可用", "秒扫不可用"].includes(row.state) ||
                          (row.score != null && !row.eligible) || (row.speed != null && row.score == null) ||
                          (row.score == null && row.probe_alive === false);

  const REGION_LABELS = {HK: "香港", JP: "日本", SG: "新加坡", US: "美国", TW: "台湾", KR: "韩国", EU: "欧洲", OTHER: "其他"};

  function searchTokens(queryText) {
    return (queryText || "").trim().toLocaleLowerCase().split(/\s+/).filter(Boolean);
  }

  function matchesSearch(tokens, fields) {
    if (!tokens.length) return true;
    const hay = fields.filter(Boolean).join(" ").toLocaleLowerCase();
    return tokens.every(tok => hay.includes(tok));
  }

  function bucketCounts(rows, profiles, queryText = "", regionFilter = "all") {
    const selectedProfiles = new Set((profiles || []).filter(p => p.selected).map(p => p.uid));
    const tokens = searchTokens(queryText);
    const region = regionFilter && regionFilter !== "all" ? regionFilter : null;
    const counts = {all: 0, valid: 0, testing: 0, failed: 0};
    for (const row of (rows || [])) {
      if (!selectedProfiles.has(row.uid)) continue;
      if (region && row.region !== region) continue;
      if (!matchesSearch(tokens, [row.name, row.profile, row.node_type, row.uid, row.region, REGION_LABELS[row.region]])) continue;
      counts.all += 1;
      if (isValid(row)) counts.valid += 1;
      if (isTesting(row)) counts.testing += 1;
      if (isFailed(row)) counts.failed += 1;
    }
    return counts;
  }

  function visibleRows(rows, profiles, options = {}) {
    const selectedProfiles = new Set(profiles.filter(p => p.selected).map(p => p.uid));
    const tokens = searchTokens(options.query);
    const status = options.status || "all";
    const region = options.region && options.region !== "all" ? options.region : null;
    const column = columns.has(options.sort) ? options.sort : "score";
    const ascending = options.ascending === true;
    const freezeOrder = options.freezeOrder === true && column === "score" && !ascending;
    const pinSelectedTop = options.pinSelectedTop === true;
    const filtered = rows.map((row, index) => ({row, index})).filter(({row}) => {
      if (!selectedProfiles.has(row.uid)) return false;
      if (region && row.region !== region) return false;
      if (!matchesSearch(tokens, [row.name, row.profile, row.node_type, row.uid, row.region, REGION_LABELS[row.region]])) return false;
      if (status === "valid") return isValid(row);
      if (status === "testing") return isTesting(row);
      if (status === "failed") return isFailed(row);
      return true;
    });
    if (freezeOrder) {
      if (pinSelectedTop) {
        const top = [], rest = [];
        for (const item of filtered) {
          if (item.row.selected || isTesting(item.row)) top.push(item.row);
          else rest.push(item.row);
        }
        return top.concat(rest);
      }
      return filtered.map(item => item.row);
    }
    return filtered.sort((a, b) => {
      const value = row => {
        if (column === "score") return row.eligible ? row.score : null;
        if (column === "latency") return row.latency != null ? row.latency : (row.probe_alive === true ? row.probe_latency : null);
        if (column === "jitter") return row.jitter != null ? row.jitter : (row.probe_alive === true ? row.probe_jitter : null);
        if (column === "loss") return row.successes == null ? null : Math.max(0, 6 - row.successes);
        if (column === "node_type") return row.node_type ? String(row.node_type).toUpperCase() : null;
        return row[column];
      };
      const x = value(a.row), y = value(b.row);
      if (x == null && y != null) return 1;
      if (x != null && y == null) return -1;
      if (x == null) {
        if (column === "score") {
          const s1a = a.row.eligible && a.row.stage1_score != null ? a.row.stage1_score : null;
          const s1b = b.row.eligible && b.row.stage1_score != null ? b.row.stage1_score : null;
          if (s1a != null && s1b == null) return -1;
          if (s1a == null && s1b != null) return 1;
          if (s1a != null && s1b != null && s1a !== s1b) return s1b - s1a;
          const pa = a.row.eligible && a.row.probe_alive === true && a.row.probe_latency != null ? a.row.probe_latency : null;
          const pb = b.row.eligible && b.row.probe_alive === true && b.row.probe_latency != null ? b.row.probe_latency : null;
          if (pa != null && pb == null) return -1;
          if (pa == null && pb != null) return 1;
          if (pa != null && pb != null && pa !== pb) return pa - pb;
          const deadA = a.row.probe_alive === false, deadB = b.row.probe_alive === false;
          if (deadA !== deadB) return deadA ? 1 : -1;
          const selA = a.row.selected === true, selB = b.row.selected === true;
          if (selA !== selB) return selA ? -1 : 1;
        }
        return a.index - b.index;
      }
      const difference = typeof x === "string" ? x.localeCompare(y) : x - y;
      return difference ? (ascending ? difference : -difference) : a.index - b.index;
    }).map(item => item.row);
  }

  function historyRows(summaries, profiles, options = {}) {
    const selectedProfiles = new Set(profiles.filter(p => p.selected).map(p => p.uid));
    const selectedOnly = options.selectedOnly === true;
    const region = options.region && options.region !== "all" ? options.region : null;
    const tokens = searchTokens(options.query);
    const column = historyColumns.has(options.sort) ? options.sort : "rank";
    const ascending = options.ascending === true;
    const list = (summaries || []).map((item, index) => ({item, index})).filter(({item}) => {
      if (selectedOnly && !selectedProfiles.has(item.uid)) return false;
      if (region && item.region !== region) return false;
      if (!matchesSearch(tokens, [item.name, item.profile, item.node_type, item.uid, item.region, REGION_LABELS[item.region]])) return false;
      return true;
    });
    if (column === "rank" && !ascending) return list.map(x => x.item);
    return list.sort((a, b) => {
      if (column === "rank") return ascending ? a.index - b.index : b.index - a.index;
      const val = item => {
        if (column === "weighted_median_latency_ms" || column === "weighted_median_speed_bps") {
          return item.success_count > 0 ? item[column] : null;
        }
        return item[column];
      };
      const x = val(a.item), y = val(b.item);
      if (x == null && y != null) return 1;
      if (x != null && y == null) return -1;
      if (x == null) return a.index - b.index;
      const diff = typeof x === "string" ? x.localeCompare(y) : x - y;
      return diff ? (ascending ? diff : -diff) : a.index - b.index;
    }).map(x => x.item);
  }

  return Object.freeze({visibleRows, historyRows, bucketCounts});
})();

if (typeof module !== "undefined" && module.exports) module.exports = RowModel;
