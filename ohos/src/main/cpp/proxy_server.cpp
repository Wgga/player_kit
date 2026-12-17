#include "proxy_server.h"

#include <arpa/inet.h>
#include <dirent.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <map>
#include <mutex>
#include <string>
#include <utility>
#include <vector>

#include <hilog/log.h>

// 全局状态
static std::atomic<bool> g_running{false};
static std::atomic<int> g_port{0};
static std::atomic<uint64_t> g_next_id{1};
static int g_listen_fd = -1;
static pthread_t g_accept_thread;
static std::mutex g_urls_mutex;
static std::map<std::string, std::string> g_urls;

namespace {

constexpr int kMaxHeaderBytes = 64 * 1024;
constexpr int kConnectTimeoutMs = 5000;
constexpr int kIoTimeoutSec = 30;

bool SendAll(int fd, const char* data, size_t size);
bool SendAll(int fd, const std::string& data);

void LogInfo(const std::string& message) {
  OH_LOG_Print(LOG_APP, LOG_INFO, 0x0000, "PK_PROXY", "%{public}s", message.c_str());
}

void LogError(const std::string& message) {
  OH_LOG_Print(LOG_APP, LOG_ERROR, 0x0000, "PK_PROXY", "%{public}s", message.c_str());
}

std::string Trim(const std::string& value) {
  size_t begin = value.find_first_not_of(" \t\r\n");
  if (begin == std::string::npos) {
    return "";
  }
  size_t end = value.find_last_not_of(" \t\r\n");
  return value.substr(begin, end - begin + 1);
}

std::string ToLower(std::string value) {
  for (char& c : value) {
    c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
  }
  return value;
}

struct UrlParts {
  std::string host;
  int port = 80;
  std::string path;
};

bool ParseHttpUrl(const std::string& url, UrlParts* out) {
  if (url.rfind("http://", 0) != 0) {
    return false;
  }
  std::string rest = url.substr(7);
  size_t slash = rest.find('/');
  std::string host_port = slash == std::string::npos ? rest : rest.substr(0, slash);
  out->path = slash == std::string::npos ? "/" : rest.substr(slash);
  size_t colon = host_port.find(':');
  if (colon == std::string::npos) {
    out->host = host_port;
    out->port = 80;
  } else {
    out->host = host_port.substr(0, colon);
    out->port = std::atoi(host_port.substr(colon + 1).c_str());
    if (out->port <= 0) {
      out->port = 80;
    }
  }
  return !out->host.empty();
}

// ---- 磁盘缓存 ----

constexpr int64_t kMinCacheBytes = 16LL * 1024 * 1024;
constexpr int64_t kMaxCacheBytes = 2LL * 1024 * 1024 * 1024;
constexpr int64_t kDefaultCacheBytes = 200LL * 1024 * 1024;
constexpr int64_t kCacheSegmentBytes = 2LL * 1024 * 1024;

int64_t WriteAt(int fd, const char* data, size_t size, int64_t offset);

struct CacheSegment {
  uint64_t access = 0;
  std::vector<std::pair<int64_t, int64_t>> ranges;
};

struct CacheEntry {
  std::string url;
  std::string content_type;
  int64_t total_size = -1;
  std::map<int64_t, CacheSegment> segments;
  int active = 0;
};

struct CacheWrite {
  int64_t offset = 0;
  int64_t total = 0;
  std::string key;
  std::string base_path;
  bool leased = false;
};

struct CacheSink {
  std::string base_path;
  int fd = -1;
  int64_t seg_index = -1;
  int64_t offset = 0;
  int64_t written = 0;

  void Write(const char* data, size_t size) {
    size_t done = 0;
    while (done < size) {
      int64_t pos = offset + written;
      int64_t idx = pos / kCacheSegmentBytes;
      int64_t seg_start = idx * kCacheSegmentBytes;
      if (idx != seg_index) {
        if (fd >= 0) {
          close(fd);
        }
        fd = -1;
        seg_index = -1;
        std::string path = base_path + "." + std::to_string(idx) + ".seg";
        fd = open(path.c_str(), O_RDWR | O_CREAT, 0600);
        if (fd < 0) {
          return;
        }
        seg_index = idx;
      }
      int64_t seg_end = seg_start + kCacheSegmentBytes;
      size_t piece = static_cast<size_t>(
          std::min<int64_t>(static_cast<int64_t>(size - done), seg_end - pos));
      int64_t n = WriteAt(fd, data + done, piece, pos - seg_start);
      if (n <= 0) {
        return;
      }
      written += n;
      done += static_cast<size_t>(n);
    }
  }

  void Close() {
    if (fd >= 0) {
      close(fd);
      fd = -1;
    }
    seg_index = -1;
  }
};

enum class RangeParse {
  kNone,
  kValid,
  kUnsupported,
};

enum class CacheHit {
  kMiss,
  kServed,
};

std::mutex g_cache_mutex;
std::string g_cache_dir;
int64_t g_cache_max_bytes = 0;
uint64_t g_cache_clock = 0;
std::map<std::string, CacheEntry> g_cache_entries;

std::string UrlHash(const std::string& url) {
  uint64_t hash = 1469598103934665603ULL;
  for (unsigned char c : url) {
    hash ^= c;
    hash *= 1099511628211ULL;
  }
  char buffer[17];
  snprintf(buffer, sizeof(buffer), "%016llx", static_cast<unsigned long long>(hash));
  return std::string(buffer);
}

std::string EntryPathLocked(const std::string& key, const char* suffix) {
  return g_cache_dir + "/" + key + suffix;
}

std::string SegmentPath(const std::string& base_path, int64_t index) {
  return base_path + "." + std::to_string(index) + ".seg";
}

bool IsAllDigits(const std::string& value) {
  if (value.empty()) {
    return false;
  }
  for (char c : value) {
    if (!std::isdigit(static_cast<unsigned char>(c))) {
      return false;
    }
  }
  return true;
}

void NormalizeRanges(std::vector<std::pair<int64_t, int64_t>>* ranges) {
  if (ranges->empty()) {
    return;
  }
  std::sort(ranges->begin(), ranges->end());
  std::vector<std::pair<int64_t, int64_t>> merged;
  for (const auto& range : *ranges) {
    if (range.second <= range.first) {
      continue;
    }
    if (!merged.empty() && range.first <= merged.back().second) {
      if (range.second > merged.back().second) {
        merged.back().second = range.second;
      }
    } else {
      merged.push_back(range);
    }
  }
  ranges->swap(merged);
}

int64_t SegmentBytes(const CacheSegment& segment) {
  int64_t total = 0;
  for (const auto& range : segment.ranges) {
    total += range.second - range.first;
  }
  return total;
}

int64_t EntryBytes(const CacheEntry& entry) {
  int64_t total = 0;
  for (const auto& item : entry.segments) {
    total += SegmentBytes(item.second);
  }
  return total;
}

bool IsSegmentCovered(const CacheSegment& segment, int64_t start, int64_t end) {
  for (const auto& range : segment.ranges) {
    if (range.first <= start && range.second >= end) {
      return true;
    }
    if (range.first > start) {
      break;
    }
  }
  return false;
}

bool IsRangeCovered(const CacheEntry& entry, int64_t start, int64_t end) {
  if (start >= end) {
    return false;
  }
  int64_t idx = start / kCacheSegmentBytes;
  int64_t pos = start;
  while (pos < end) {
    auto it = entry.segments.find(idx);
    if (it == entry.segments.end()) {
      return false;
    }
    int64_t seg_end = (idx + 1) * kCacheSegmentBytes;
    int64_t piece_end = std::min(end, seg_end);
    if (!IsSegmentCovered(it->second, pos, piece_end)) {
      return false;
    }
    pos = piece_end;
    ++idx;
  }
  return true;
}

void TouchEntryRange(CacheEntry* entry, int64_t start, int64_t end) {
  if (end <= start) {
    return;
  }
  int64_t idx = start / kCacheSegmentBytes;
  int64_t pos = start;
  while (pos < end) {
    auto it = entry->segments.find(idx);
    if (it != entry->segments.end()) {
      it->second.access = ++g_cache_clock;
    }
    int64_t seg_end = (idx + 1) * kCacheSegmentBytes;
    pos = std::min(end, seg_end);
    ++idx;
  }
}

void AddEntryRange(CacheEntry* entry, int64_t start, int64_t end) {
  if (end <= start) {
    return;
  }
  int64_t idx = start / kCacheSegmentBytes;
  int64_t pos = start;
  while (pos < end) {
    int64_t seg_start = idx * kCacheSegmentBytes;
    int64_t seg_end = seg_start + kCacheSegmentBytes;
    int64_t piece_end = std::min(end, seg_end);
    CacheSegment& segment = entry->segments[idx];
    segment.access = ++g_cache_clock;
    segment.ranges.push_back({pos, piece_end});
    NormalizeRanges(&segment.ranges);
    pos = piece_end;
    ++idx;
  }
}

std::string ReadFileString(const std::string& path) {
  int fd = open(path.c_str(), O_RDONLY);
  if (fd < 0) {
    return "";
  }
  std::string data;
  char buffer[4096];
  while (data.size() < 1024 * 1024) {
    ssize_t n = read(fd, buffer, sizeof(buffer));
    if (n < 0 && errno == EINTR) {
      continue;
    }
    if (n <= 0) {
      break;
    }
    data.append(buffer, static_cast<size_t>(n));
  }
  close(fd);
  return data;
}

std::vector<std::string> SplitSpaces(const std::string& line) {
  std::vector<std::string> tokens;
  size_t start = 0;
  while (start < line.size()) {
    size_t end = line.find(' ', start);
    if (end == std::string::npos) {
      end = line.size();
    }
    if (end > start) {
      tokens.push_back(line.substr(start, end - start));
    }
    start = end + 1;
  }
  return tokens;
}

bool ReadMeta(const std::string& path, CacheEntry* entry) {
  std::string data = ReadFileString(path);
  if (data.empty()) {
    return false;
  }
  std::vector<std::string> lines;
  size_t start = 0;
  while (true) {
    size_t end = data.find('\n', start);
    if (end == std::string::npos) {
      end = data.size();
    }
    std::string line = data.substr(start, end - start);
    if (!line.empty() && line.back() == '\r') {
      line.pop_back();
    }
    lines.push_back(line);
    if (end >= data.size()) {
      break;
    }
    start = end + 1;
  }
  if (lines.size() < 5 || lines[0] != "player_kit_cache 2") {
    return false;
  }
  entry->url = lines[1];
  entry->content_type = lines[2] == "-" ? "" : lines[2];
  char* endp = nullptr;
  entry->total_size = std::strtoll(lines[3].c_str(), &endp, 10);
  if (endp == lines[3].c_str() || entry->total_size <= 0) {
    return false;
  }
  long seg_count = std::strtol(lines[4].c_str(), &endp, 10);
  if (seg_count < 0 || seg_count > 1000000 || lines.size() < static_cast<size_t>(5 + seg_count)) {
    return false;
  }
  entry->segments.clear();
  for (long i = 0; i < seg_count; ++i) {
    std::vector<std::string> tokens = SplitSpaces(lines[5 + i]);
    if (tokens.size() < 4) {
      return false;
    }
    int64_t index = std::strtoll(tokens[0].c_str(), nullptr, 10);
    uint64_t access = std::strtoull(tokens[1].c_str(), nullptr, 10);
    long range_count = std::strtol(tokens[2].c_str(), nullptr, 10);
    if (index < 0 || range_count <= 0 || tokens.size() != static_cast<size_t>(3 + range_count * 2)) {
      return false;
    }
    int64_t seg_start = index * kCacheSegmentBytes;
    int64_t seg_end = seg_start + kCacheSegmentBytes;
    CacheSegment segment;
    segment.access = access;
    for (long j = 0; j < range_count; ++j) {
      int64_t range_start = std::strtoll(tokens[3 + j * 2].c_str(), nullptr, 10);
      int64_t range_end = std::strtoll(tokens[4 + j * 2].c_str(), nullptr, 10);
      if (range_start < seg_start || range_end > seg_end || range_end <= range_start) {
        return false;
      }
      segment.ranges.push_back({range_start, range_end});
    }
    NormalizeRanges(&segment.ranges);
    if (!entry->segments.emplace(index, segment).second) {
      return false;
    }
  }
  entry->active = 0;
  return true;
}

bool WriteFull(int fd, const std::string& data) {
  size_t offset = 0;
  while (offset < data.size()) {
    ssize_t n = write(fd, data.data() + offset, data.size() - offset);
    if (n < 0 && errno == EINTR) {
      continue;
    }
    if (n <= 0) {
      return false;
    }
    offset += static_cast<size_t>(n);
  }
  return true;
}

int64_t WriteAt(int fd, const char* data, size_t size, int64_t offset) {
  size_t done = 0;
  while (done < size) {
    ssize_t n = pwrite(fd, data + done, size - done, static_cast<off_t>(offset + static_cast<int64_t>(done)));
    if (n < 0 && errno == EINTR) {
      continue;
    }
    if (n <= 0) {
      break;
    }
    done += static_cast<size_t>(n);
  }
  return static_cast<int64_t>(done);
}

void PersistEntryLocked(const std::string& key, const CacheEntry& entry) {
  if (g_cache_dir.empty()) {
    return;
  }
  std::string text = "player_kit_cache 2\n";
  text += entry.url + "\n";
  text += (entry.content_type.empty() ? "-" : entry.content_type) + "\n";
  text += std::to_string(entry.total_size) + "\n";
  text += std::to_string(entry.segments.size()) + "\n";
  for (const auto& item : entry.segments) {
    const CacheSegment& segment = item.second;
    text += std::to_string(item.first) + " " + std::to_string(segment.access) + " " +
        std::to_string(segment.ranges.size());
    for (const auto& range : segment.ranges) {
      text += " " + std::to_string(range.first) + " " + std::to_string(range.second);
    }
    text += "\n";
  }
  std::string path = EntryPathLocked(key, ".meta");
  std::string temp = path + ".tmp";
  int fd = open(temp.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0600);
  if (fd < 0) {
    return;
  }
  bool ok = WriteFull(fd, text);
  close(fd);
  if (!ok) {
    unlink(temp.c_str());
    return;
  }
  rename(temp.c_str(), path.c_str());
}

void RemoveSegmentsLocked(const std::string& key) {
  if (g_cache_dir.empty()) {
    return;
  }
  DIR* dir = opendir(g_cache_dir.c_str());
  if (dir == nullptr) {
    return;
  }
  std::string prefix = key + ".";
  while (dirent* item = readdir(dir)) {
    std::string name = item->d_name;
    if (name.size() > prefix.size() + 4 && name.compare(0, prefix.size(), prefix) == 0 &&
        name.compare(name.size() - 4, 4, ".seg") == 0) {
      std::string path = g_cache_dir + "/" + name;
      unlink(path.c_str());
    }
  }
  closedir(dir);
}

void DropEntryLocked(std::map<std::string, CacheEntry>::iterator it) {
  std::string meta_path = EntryPathLocked(it->first, ".meta");
  RemoveSegmentsLocked(it->first);
  unlink(meta_path.c_str());
  g_cache_entries.erase(it);
}

void PruneLocked() {
  if (g_cache_dir.empty() || g_cache_max_bytes <= 0) {
    return;
  }
  int64_t total = 0;
  for (const auto& item : g_cache_entries) {
    total += EntryBytes(item.second);
  }
  if (total <= g_cache_max_bytes) {
    return;
  }
  struct Candidate {
    uint64_t access;
    int64_t index;
    std::string key;
  };
  std::vector<Candidate> candidates;
  for (const auto& item : g_cache_entries) {
    if (item.second.active > 0) {
      continue;
    }
    for (const auto& segment : item.second.segments) {
      if (SegmentBytes(segment.second) > 0) {
        candidates.push_back({segment.second.access, segment.first, item.first});
      }
    }
  }
  std::sort(candidates.begin(), candidates.end(),
            [](const Candidate& lhs, const Candidate& rhs) {
              if (lhs.access != rhs.access) {
                return lhs.access < rhs.access;
              }
              if (lhs.index != rhs.index) {
                return lhs.index < rhs.index;
              }
              return lhs.key < rhs.key;
            });
  for (const auto& candidate : candidates) {
    if (total <= g_cache_max_bytes) {
      break;
    }
    auto it = g_cache_entries.find(candidate.key);
    if (it == g_cache_entries.end()) {
      continue;
    }
    auto seg_it = it->second.segments.find(candidate.index);
    if (seg_it == it->second.segments.end()) {
      continue;
    }
    int64_t bytes = SegmentBytes(seg_it->second);
    total -= bytes;
    it->second.segments.erase(seg_it);
    std::string seg_path = SegmentPath(g_cache_dir + "/" + candidate.key, candidate.index);
    unlink(seg_path.c_str());
    LogInfo("cache evict segment key=" + candidate.key + " idx=" + std::to_string(candidate.index) +
            " bytes=" + std::to_string(bytes));
    if (it->second.segments.empty()) {
      DropEntryLocked(it);
    } else {
      PersistEntryLocked(candidate.key, it->second);
    }
  }
}

void LoadCacheLocked() {
  DIR* dir = opendir(g_cache_dir.c_str());
  if (dir == nullptr) {
    return;
  }
  while (dirent* item = readdir(dir)) {
    std::string name = item->d_name;
    if (name.size() < 6 || name.compare(name.size() - 5, 5, ".meta") != 0) {
      continue;
    }
    std::string key = name.substr(0, name.size() - 5);
    std::string meta_path = g_cache_dir + "/" + name;
    CacheEntry entry;
    if (!ReadMeta(meta_path, &entry) || entry.url.empty()) {
      RemoveSegmentsLocked(key);
      unlink(meta_path.c_str());
      continue;
    }
    std::string base_path = g_cache_dir + "/" + key;
    for (auto seg_it = entry.segments.begin(); seg_it != entry.segments.end();) {
      if (access(SegmentPath(base_path, seg_it->first).c_str(), F_OK) != 0) {
        seg_it = entry.segments.erase(seg_it);
      } else {
        ++seg_it;
      }
    }
    if (entry.segments.empty()) {
      RemoveSegmentsLocked(key);
      unlink(meta_path.c_str());
      continue;
    }
    for (const auto& segment : entry.segments) {
      if (segment.second.access > g_cache_clock) {
        g_cache_clock = segment.second.access;
      }
    }
    g_cache_entries[key] = entry;
  }
  closedir(dir);

  DIR* seg_dir = opendir(g_cache_dir.c_str());
  if (seg_dir != nullptr) {
    while (dirent* item = readdir(seg_dir)) {
      std::string name = item->d_name;
      if (name.size() < 6 || name.compare(name.size() - 4, 4, ".seg") != 0) {
        continue;
      }
      size_t dot = name.find('.');
      bool keep = false;
      if (dot != std::string::npos && dot > 0) {
        std::string key = name.substr(0, dot);
        std::string idx_text = name.substr(dot + 1, name.size() - 4 - (dot + 1));
        auto it = g_cache_entries.find(key);
        if (it != g_cache_entries.end() && IsAllDigits(idx_text)) {
          keep = it->second.segments.find(std::atoll(idx_text.c_str())) != it->second.segments.end();
        }
      }
      if (!keep) {
        std::string path = g_cache_dir + "/" + name;
        unlink(path.c_str());
      }
    }
    closedir(seg_dir);
  }
  PruneLocked();
}

RangeParse ParseRangeHeader(const std::map<std::string, std::string>& headers,
                            int64_t* start,
                            int64_t* end) {
  auto it = headers.find("range");
  if (it == headers.end()) {
    return RangeParse::kNone;
  }
  std::string value = ToLower(Trim(it->second));
  if (value.rfind("bytes=", 0) != 0) {
    return RangeParse::kUnsupported;
  }
  std::string spec = Trim(value.substr(6));
  if (spec.find(',') != std::string::npos) {
    return RangeParse::kUnsupported;
  }
  size_t dash = spec.find('-');
  if (dash == std::string::npos || dash == 0 || dash + 1 > spec.size()) {
    return RangeParse::kUnsupported;
  }
  std::string start_text = spec.substr(0, dash);
  std::string end_text = spec.substr(dash + 1);
  if (!IsAllDigits(start_text) || (!end_text.empty() && !IsAllDigits(end_text))) {
    return RangeParse::kUnsupported;
  }
  *start = std::atoll(start_text.c_str());
  *end = end_text.empty() ? -1 : std::atoll(end_text.c_str());
  if (*end >= 0 && *end < *start) {
    return RangeParse::kUnsupported;
  }
  return RangeParse::kValid;
}

bool ParseContentRange(const std::string& value, int64_t* start, int64_t* total) {
  std::string lower = ToLower(Trim(value));
  if (lower.rfind("bytes", 0) != 0) {
    return false;
  }
  size_t space = lower.find(' ');
  if (space == std::string::npos) {
    return false;
  }
  std::string rest = Trim(lower.substr(space + 1));
  size_t dash = rest.find('-');
  size_t slash = rest.find('/');
  if (dash == std::string::npos || slash == std::string::npos || slash < dash + 1) {
    return false;
  }
  std::string start_text = rest.substr(0, dash);
  std::string total_text = rest.substr(slash + 1);
  if (!IsAllDigits(start_text) || !IsAllDigits(total_text)) {
    return false;
  }
  *start = std::atoll(start_text.c_str());
  *total = std::atoll(total_text.c_str());
  return *start >= 0 && *total > 0 && *start < *total;
}

CacheHit TryServeFromCache(int client_fd,
                           const std::string& url,
                           RangeParse range_kind,
                           int64_t req_start,
                           int64_t req_end) {
  std::string key;
  std::string content_type;
  std::string base_path;
  int64_t total = 0;
  int64_t start = 0;
  int64_t end = 0;
  bool partial = false;
  {
    std::lock_guard<std::mutex> lock(g_cache_mutex);
    if (g_cache_dir.empty() || g_cache_max_bytes <= 0) {
      return CacheHit::kMiss;
    }
    key = UrlHash(url);
    auto it = g_cache_entries.find(key);
    if (it == g_cache_entries.end() || it->second.total_size <= 0) {
      return CacheHit::kMiss;
    }
    CacheEntry& entry = it->second;
    total = entry.total_size;
    if (range_kind == RangeParse::kValid) {
      start = req_start;
      if (start >= total) {
        return CacheHit::kMiss;
      }
      end = req_end < 0 ? total - 1 : std::min(req_end, total - 1);
      partial = true;
    } else {
      start = 0;
      end = total - 1;
      partial = false;
    }
    if (end < start || !IsRangeCovered(entry, start, end + 1)) {
      return CacheHit::kMiss;
    }
    base_path = g_cache_dir + "/" + key;
    bool missing = false;
    int64_t idx = start / kCacheSegmentBytes;
    while (idx * kCacheSegmentBytes <= end) {
      if (access(SegmentPath(base_path, idx).c_str(), F_OK) != 0) {
        missing = true;
        break;
      }
      ++idx;
    }
    if (missing) {
      DropEntryLocked(it);
      return CacheHit::kMiss;
    }
    content_type = entry.content_type.empty() ? "video/mp4" : entry.content_type;
    entry.active++;
  }

  std::string head = partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n";
  head += "Content-Type: " + content_type + "\r\n";
  head += "Accept-Ranges: bytes\r\n";
  head += "Content-Length: " + std::to_string(end - start + 1) + "\r\n";
  if (partial) {
    head += "Content-Range: bytes " + std::to_string(start) + "-" + std::to_string(end) +
        "/" + std::to_string(total) + "\r\n";
  }
  head += "Connection: close\r\n\r\n";

  bool clean = true;
  if (SendAll(client_fd, head)) {
    char buffer[64 * 1024];
    int fd = -1;
    int64_t open_idx = -1;
    int64_t pos = start;
    while (pos <= end) {
      int64_t idx = pos / kCacheSegmentBytes;
      if (idx != open_idx) {
        if (fd >= 0) {
          close(fd);
        }
        fd = open(SegmentPath(base_path, idx).c_str(), O_RDONLY);
        open_idx = idx;
        if (fd < 0) {
          clean = false;
          break;
        }
      }
      int64_t seg_end = (idx + 1) * kCacheSegmentBytes;
      int64_t chunk_end = std::min(end + 1, seg_end);
      size_t want = static_cast<size_t>(
          std::min<int64_t>(static_cast<int64_t>(sizeof(buffer)), chunk_end - pos));
      ssize_t n = pread(fd, buffer, want, static_cast<off_t>(pos - idx * kCacheSegmentBytes));
      if (n < 0 && errno == EINTR) {
        continue;
      }
      if (n <= 0) {
        clean = false;
        break;
      }
      if (!SendAll(client_fd, buffer, static_cast<size_t>(n))) {
        break;
      }
      pos += n;
    }
    if (fd >= 0) {
      close(fd);
    }
  }

  {
    std::lock_guard<std::mutex> lock(g_cache_mutex);
    auto it = g_cache_entries.find(key);
    if (it != g_cache_entries.end()) {
      if (it->second.active > 0) {
        it->second.active--;
      }
      if (clean) {
        TouchEntryRange(&it->second, start, end + 1);
        PersistEntryLocked(key, it->second);
        PruneLocked();
      } else {
        DropEntryLocked(it);
      }
    }
  }
  LogInfo("cache hit key=" + key + " range=" + std::to_string(start) + "-" + std::to_string(end) +
          " partial=" + (partial ? "1" : "0"));
  return CacheHit::kServed;
}

bool PrepareCacheWrite(const std::string& url,
                       int status,
                       const std::string& content_type_value,
                       const std::string& content_length_value,
                       const std::string& content_range_value,
                       const std::string& transfer_encoding_value,
                       CacheWrite* out) {
  if (ToLower(transfer_encoding_value).find("chunked") != std::string::npos) {
    return false;
  }
  int64_t write_start = 0;
  int64_t total = -1;
  if (status == 206) {
    if (!ParseContentRange(content_range_value, &write_start, &total)) {
      return false;
    }
  } else if (status == 200) {
    if (!IsAllDigits(Trim(content_length_value))) {
      return false;
    }
    total = std::atoll(content_length_value.c_str());
    write_start = 0;
    if (total <= 0) {
      return false;
    }
  } else {
    return false;
  }
  if (total <= 0 || write_start < 0 || write_start >= total) {
    return false;
  }

  std::lock_guard<std::mutex> lock(g_cache_mutex);
  if (g_cache_dir.empty() || g_cache_max_bytes <= 0) {
    return false;
  }
  std::string key = UrlHash(url);
  auto it = g_cache_entries.find(key);
  if (it == g_cache_entries.end()) {
    CacheEntry entry;
    entry.url = url;
    entry.content_type = content_type_value;
    entry.total_size = total;
    it = g_cache_entries.emplace(key, entry).first;
  } else if (it->second.total_size > 0 && it->second.total_size != total) {
    // 同一 URL 资源长度变化，旧分段作废
    it->second.segments.clear();
    RemoveSegmentsLocked(key);
  }
  if (it->second.content_type.empty() && !content_type_value.empty()) {
    it->second.content_type = content_type_value;
  }
  it->second.total_size = total;
  it->second.active++;
  out->offset = write_start;
  out->total = total;
  out->key = key;
  out->base_path = g_cache_dir + "/" + key;
  out->leased = true;
  return true;
}

void FinishCacheWrite(CacheWrite* write, int64_t written, const std::string& content_type) {
  if (!write->leased) {
    return;
  }
  write->leased = false;
  std::lock_guard<std::mutex> lock(g_cache_mutex);
  auto it = g_cache_entries.find(write->key);
  if (it == g_cache_entries.end()) {
    return;
  }
  if (written > 0) {
    it->second.total_size = write->total;
    if (it->second.content_type.empty() && !content_type.empty()) {
      it->second.content_type = content_type;
    }
    AddEntryRange(&it->second, write->offset, write->offset + written);
    PersistEntryLocked(write->key, it->second);
  } else if (it->second.segments.empty()) {
    DropEntryLocked(it);
    return;
  }
  if (it->second.active > 0) {
    it->second.active--;
  }
  PruneLocked();
}

void SetTimeout(int fd) {
  timeval tv{};
  tv.tv_sec = kIoTimeoutSec;
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
}

int ConnectTcpOnce(const std::string& host, int port, int timeout_ms) {
  addrinfo hints{};
  hints.ai_family = AF_INET;
  hints.ai_socktype = SOCK_STREAM;
  addrinfo* result = nullptr;
  std::string port_text = std::to_string(port);
  if (getaddrinfo(host.c_str(), port_text.c_str(), &hints, &result) != 0 || result == nullptr) {
    LogError("dns fail host=" + host);
    return -1;
  }

  int fd = -1;
  for (addrinfo* item = result; item != nullptr; item = item->ai_next) {
    int candidate = socket(item->ai_family, item->ai_socktype, item->ai_protocol);
    if (candidate < 0) {
      continue;
    }
    int flags = fcntl(candidate, F_GETFL, 0);
    fcntl(candidate, F_SETFL, flags | O_NONBLOCK);
    int rc = connect(candidate, item->ai_addr, item->ai_addrlen);
    if (rc != 0 && errno != EINPROGRESS) {
      close(candidate);
      continue;
    }
    if (rc != 0) {
      pollfd pfd{};
      pfd.fd = candidate;
      pfd.events = POLLOUT;
      int ready = poll(&pfd, 1, timeout_ms);
      if (ready <= 0) {
        close(candidate);
        continue;
      }
      int error = 0;
      socklen_t len = sizeof(error);
      getsockopt(candidate, SOL_SOCKET, SO_ERROR, &error, &len);
      if (error != 0) {
        close(candidate);
        continue;
      }
    }
    fcntl(candidate, F_SETFL, flags);
    int one = 1;
    setsockopt(candidate, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    SetTimeout(candidate);
    fd = candidate;
    break;
  }

  freeaddrinfo(result);
  if (fd < 0) {
    LogError("connect fail host=" + host + " port=" + std::to_string(port));
  }
  return fd;
}

int ConnectTcp(const std::string& host, int port, int timeout_ms) {
  for (int attempt = 0; attempt < 3; ++attempt) {
    int fd = ConnectTcpOnce(host, port, timeout_ms);
    if (fd >= 0) {
      return fd;
    }
    usleep(150 * 1000);
  }
  return -1;
}

bool SendAll(int fd, const char* data, size_t size) {
  size_t offset = 0;
  while (offset < size) {
    ssize_t n = send(fd, data + offset, size - offset, MSG_NOSIGNAL);
    if (n <= 0) {
      return false;
    }
    offset += static_cast<size_t>(n);
  }
  return true;
}

bool SendAll(int fd, const std::string& data) {
  return SendAll(fd, data.data(), data.size());
}

bool ReadUntil(int fd, std::string* buffer, const char* delimiter, size_t max_bytes) {
  char temp[8192];
  while (buffer->find(delimiter) == std::string::npos) {
    ssize_t n = recv(fd, temp, sizeof(temp), 0);
    if (n <= 0) {
      return false;
    }
    buffer->append(temp, static_cast<size_t>(n));
    if (buffer->size() > max_bytes) {
      return false;
    }
  }
  return true;
}

std::map<std::string, std::string> ParseHeaderBlock(const std::string& block) {
  std::map<std::string, std::string> headers;
  size_t start = 0;
  while (start < block.size()) {
    size_t end = block.find("\r\n", start);
    if (end == std::string::npos) {
      end = block.size();
    }
    std::string line = block.substr(start, end - start);
    size_t colon = line.find(':');
    if (colon != std::string::npos) {
      headers[ToLower(Trim(line.substr(0, colon)))] = Trim(line.substr(colon + 1));
    }
    start = end + 2;
  }
  return headers;
}

void SendSimple(int fd, int code, const std::string& reason, const std::string& body) {
  std::string response = "HTTP/1.1 " + std::to_string(code) + " " + reason + "\r\n";
  response += "Content-Type: text/plain\r\n";
  response += "Content-Length: " + std::to_string(body.size()) + "\r\n";
  response += "Connection: close\r\n\r\n";
  response += body;
  SendAll(fd, response);
}

std::string BuildUpstreamRequest(
    const std::string& method,
    const UrlParts& url,
    const std::map<std::string, std::string>& headers) {
  std::string request = method + " " + url.path + " HTTP/1.1\r\n";
  request += "Host: " + url.host + "\r\n";
  request += "Connection: close\r\n";
  request += "User-Agent: player_kit_proxy/1.0\r\n";
  auto range = headers.find("range");
  if (range != headers.end()) {
    request += "Range: " + range->second + "\r\n";
  }
  auto accept = headers.find("accept");
  if (accept != headers.end()) {
    request += "Accept: " + accept->second + "\r\n";
  }
  request += "\r\n";
  return request;
}

int64_t PumpBody(
    int from,
    int to,
    const std::string& prefix,
    int64_t content_length,
    bool chunked,
    CacheSink* sink = nullptr) {
  int64_t total = 0;
  auto push = [&](const char* data, size_t size) -> bool {
    if (sink != nullptr) {
      sink->Write(data, size);
    }
    return SendAll(to, data, size);
  };
  if (!prefix.empty()) {
    if (!push(prefix.data(), prefix.size())) {
      return total;
    }
    total += static_cast<int64_t>(prefix.size());
  }

  char buffer[64 * 1024];
  while (true) {
    if (!chunked && content_length >= 0 && total >= content_length) {
      break;
    }
    ssize_t n = recv(from, buffer, sizeof(buffer), 0);
    if (n < 0 && errno == EINTR) {
      continue;
    }
    if (n <= 0) {
      break;
    }
    if (!push(buffer, static_cast<size_t>(n))) {
      break;
    }
    total += n;
  }
  return total;
}

struct Upstream {
  int fd = -1;
  std::string host;
  int port = 0;
};

void CloseUpstream(Upstream* upstream) {
  if (upstream->fd >= 0) {
    close(upstream->fd);
    upstream->fd = -1;
  }
  upstream->host.clear();
  upstream->port = 0;
}

bool EnsureUpstream(Upstream* upstream, const UrlParts& url) {
  if (upstream->fd >= 0 && upstream->host == url.host && upstream->port == url.port) {
    return true;
  }
  CloseUpstream(upstream);
  upstream->fd = ConnectTcp(url.host, url.port, kConnectTimeoutMs);
  if (upstream->fd < 0) {
    return false;
  }
  upstream->host = url.host;
  upstream->port = url.port;
  return true;
}

std::string ExtractTargetId(const std::string& target) {
  std::string path = target;
  size_t query = path.find('?');
  if (query != std::string::npos) {
    path = path.substr(0, query);
  }
  if (!path.empty() && path[0] == '/') {
    path = path.substr(1);
  }
  return path;
}

bool ReadHttpRequest(int fd, std::string* pending, std::string* request) {
  if (!ReadUntil(fd, pending, "\r\n\r\n", kMaxHeaderBytes)) {
    return false;
  }
  size_t end = pending->find("\r\n\r\n");
  if (end == std::string::npos) {
    return false;
  }
  *request = pending->substr(0, end + 4);
  pending->erase(0, end + 4);
  return true;
}

// 返回 1 继续 keep-alive，0 关闭，-1 失败
int ServeOne(int client_fd, const std::string& request, Upstream* upstream) {
  size_t line_end = request.find("\r\n");
  if (line_end == std::string::npos) {
    SendSimple(client_fd, 400, "Bad Request", "bad request line");
    return 0;
  }
  std::string request_line = request.substr(0, line_end);
  size_t first_space = request_line.find(' ');
  size_t second_space = request_line.find(' ', first_space + 1);
  if (first_space == std::string::npos || second_space == std::string::npos) {
    SendSimple(client_fd, 400, "Bad Request", "bad request line");
    return 0;
  }
  std::string method = request_line.substr(0, first_space);
  std::string target = request_line.substr(first_space + 1, second_space - first_space - 1);

  size_t header_end = request.find("\r\n\r\n");
  std::string header_block = request.substr(line_end + 2, header_end - (line_end + 2));
  auto headers = ParseHeaderBlock(header_block);

  // 回退到第一版代理：每个请求一条连接，不做客户端 keep-alive

  std::string id = ExtractTargetId(target);
  std::string url;
  {
    std::lock_guard<std::mutex> lock(g_urls_mutex);
    auto it = g_urls.find(id);
    if (it != g_urls.end()) {
      url = it->second;
    }
  }
  if (url.empty()) {
    SendSimple(client_fd, 404, "Not Found", "unknown proxy id");
    return 0;
  }

  UrlParts current;
  if (!ParseHttpUrl(url, &current)) {
    SendSimple(client_fd, 502, "Bad Gateway", "unsupported upstream url");
    return 0;
  }

  int64_t request_range_start = 0;
  int64_t request_range_end = -1;
  RangeParse range_kind = ParseRangeHeader(headers, &request_range_start, &request_range_end);
  if (method == "GET" && range_kind != RangeParse::kUnsupported &&
      TryServeFromCache(client_fd, url, range_kind, request_range_start, request_range_end) ==
          CacheHit::kServed) {
    return 0;
  }

  std::string status_line;
  std::map<std::string, std::string> upstream_headers;
  std::string body_prefix;
  int status = 0;

  for (int redirect = 0; redirect < 3; ++redirect) {
    if (!EnsureUpstream(upstream, current)) {
      status = 0;
      break;
    }
    std::string upstream_request = BuildUpstreamRequest(method, current, headers);
    if (!SendAll(upstream->fd, upstream_request)) {
      CloseUpstream(upstream);
      status = 0;
      break;
    }

    std::string response;
    if (!ReadUntil(upstream->fd, &response, "\r\n\r\n", kMaxHeaderBytes)) {
      CloseUpstream(upstream);
      status = 0;
      break;
    }

    size_t response_line_end = response.find("\r\n");
    status_line = response.substr(0, response_line_end);
    size_t response_header_end = response.find("\r\n\r\n");
    upstream_headers = ParseHeaderBlock(
        response.substr(response_line_end + 2, response_header_end - (response_line_end + 2)));
    body_prefix = response.substr(response_header_end + 4);

    size_t first = status_line.find(' ');
    status = first == std::string::npos ? 0 : std::atoi(status_line.substr(first + 1).c_str());

    if (status >= 300 && status < 400) {
      auto location = upstream_headers.find("location");
      if (location != upstream_headers.end()) {
        std::string next = location->second;
        if (next.rfind("https://", 0) == 0) {
          next = "http://" + next.substr(8);
        }
        if (next.rfind("http://", 0) == 0 && ParseHttpUrl(next, &current)) {
          CloseUpstream(upstream);
          continue;
        }
      }
    }
    break;
  }

  if (upstream->fd < 0 || status == 0) {
    LogError("502 id=" + id + " url=" + url);
    SendSimple(client_fd, 502, "Bad Gateway", "upstream failed");
    return 0;
  }

  auto content_type = upstream_headers.find("content-type");
  std::string content_type_value = content_type != upstream_headers.end() ? content_type->second : "video/mp4";
  auto content_length = upstream_headers.find("content-length");
  std::string content_length_value = content_length != upstream_headers.end() ? content_length->second : "";
  auto content_range = upstream_headers.find("content-range");
  std::string content_range_value = content_range != upstream_headers.end() ? content_range->second : "";
  auto transfer_encoding = upstream_headers.find("transfer-encoding");
  std::string transfer_encoding_value =
      transfer_encoding != upstream_headers.end() ? transfer_encoding->second : "";

  std::string client_response = status_line + "\r\n";
  client_response += "Content-Type: " + content_type_value + "\r\n";
  client_response += "Accept-Ranges: bytes\r\n";
  if (!transfer_encoding_value.empty()) {
    client_response += "Transfer-Encoding: " + transfer_encoding_value + "\r\n";
  } else if (!content_length_value.empty()) {
    client_response += "Content-Length: " + content_length_value + "\r\n";
  }
  if (!content_range_value.empty()) {
    client_response += "Content-Range: " + content_range_value + "\r\n";
  }
  client_response += "Connection: close\r\n\r\n";

  CacheWrite cache_write;
  if (method == "GET") {
    PrepareCacheWrite(url, status, content_type_value, content_length_value,
                      content_range_value, transfer_encoding_value, &cache_write);
  }
  if (!SendAll(client_fd, client_response)) {
    CloseUpstream(upstream);
    FinishCacheWrite(&cache_write, 0, content_type_value);
    return 0;
  }

  int64_t body_bytes = 0;
  bool body_complete = true;
  CacheSink cache_sink;
  if (cache_write.leased) {
    cache_sink.base_path = cache_write.base_path;
    cache_sink.offset = cache_write.offset;
  }
  if (method != "HEAD") {
    int64_t length = content_length_value.empty() ? -1 : std::atoll(content_length_value.c_str());
    bool chunked = ToLower(transfer_encoding_value).find("chunked") != std::string::npos;
    body_bytes = PumpBody(upstream->fd, client_fd, body_prefix, length, chunked,
                          cache_write.leased ? &cache_sink : nullptr);
    if (!chunked && length >= 0 && body_bytes < length) {
      body_complete = false;
    }
    if (chunked) {
      body_complete = false;
    }
  }
  cache_sink.Close();
  FinishCacheWrite(&cache_write, cache_sink.written, content_type_value);

  // 上游也不复用：每个请求结束即关闭
  CloseUpstream(upstream);

  auto range = headers.find("range");
  LogInfo("done status=" + std::to_string(status) +
      " range=" + (range != headers.end() ? range->second : "-") +
      " bytes=" + std::to_string(body_bytes) +
      " complete=" + std::to_string(body_complete));

  return 0;
}

void HandleClient(int client_fd) {
  SetTimeout(client_fd);
  std::string pending;
  std::string request;
  Upstream upstream;

  if (ReadHttpRequest(client_fd, &pending, &request)) {
    ServeOne(client_fd, request, &upstream);
  }

  CloseUpstream(&upstream);
  close(client_fd);
}

void* ClientEntry(void* arg) {
  int fd = static_cast<int>(reinterpret_cast<intptr_t>(arg));
  HandleClient(fd);
  return nullptr;
}

void* AcceptLoop(void*) {
  while (g_running.load()) {
    int fd = accept(g_listen_fd, nullptr, nullptr);
    if (fd < 0) {
      if (!g_running.load()) {
        break;
      }
      continue;
    }
    pthread_t thread;
    if (pthread_create(&thread, nullptr, ClientEntry, reinterpret_cast<void*>(static_cast<intptr_t>(fd))) == 0) {
      pthread_detach(thread);
    } else {
      close(fd);
    }
  }
  return nullptr;
}

}  // namespace

ProxyServer& ProxyServer::Instance() {
  static ProxyServer instance;
  return instance;
}

int ProxyServer::Start(const std::string& cacheDir, int64_t maxBytes) {
  if (g_running.load()) {
    return g_port.load();
  }
  if (maxBytes <= 0) {
    maxBytes = kDefaultCacheBytes;
  }
  maxBytes = std::max(kMinCacheBytes, std::min(maxBytes, kMaxCacheBytes));
  {
    std::lock_guard<std::mutex> lock(g_cache_mutex);
    g_cache_dir.clear();
    g_cache_max_bytes = 0;
    g_cache_clock = 0;
    g_cache_entries.clear();
    if (!cacheDir.empty()) {
      if (mkdir(cacheDir.c_str(), 0700) == 0 || errno == EEXIST) {
        g_cache_dir = cacheDir;
        g_cache_max_bytes = maxBytes;
        LoadCacheLocked();
      } else {
        LogError("cache dir create failed: " + cacheDir);
      }
    }
  }

  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) {
    LogError("start failed: socket");
    return 0;
  }
  int one = 1;
  setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

  sockaddr_in address{};
  address.sin_family = AF_INET;
  address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  address.sin_port = 0;
  if (bind(fd, reinterpret_cast<sockaddr*>(&address), sizeof(address)) != 0) {
    LogError("start failed: bind");
    close(fd);
    return 0;
  }
  if (listen(fd, 128) != 0) {
    LogError("start failed: listen");
    close(fd);
    return 0;
  }

  socklen_t length = sizeof(address);
  if (getsockname(fd, reinterpret_cast<sockaddr*>(&address), &length) != 0) {
    LogError("start failed: getsockname");
    close(fd);
    return 0;
  }

  g_listen_fd = fd;
  g_port.store(ntohs(address.sin_port));
  g_running.store(true);
  if (pthread_create(&g_accept_thread, nullptr, AcceptLoop, nullptr) != 0) {
    g_running.store(false);
    close(fd);
    g_listen_fd = -1;
    g_port.store(0);
    LogError("start failed: thread");
    return 0;
  }

  LogInfo("started port=" + std::to_string(g_port.load()) + " cache=" +
          (cacheDir.empty() ? "off" : cacheDir) + " max=" + std::to_string(maxBytes));
  return g_port.load();
}

void ProxyServer::Stop() {
  {
    std::lock_guard<std::mutex> lock(g_cache_mutex);
    g_cache_entries.clear();
    g_cache_dir.clear();
    g_cache_max_bytes = 0;
    g_cache_clock = 0;
  }
  if (!g_running.exchange(false)) {
    return;
  }
  if (g_listen_fd >= 0) {
    shutdown(g_listen_fd, SHUT_RDWR);
    close(g_listen_fd);
    g_listen_fd = -1;
  }
  {
    std::lock_guard<std::mutex> lock(g_urls_mutex);
    g_urls.clear();
  }
  g_port.store(0);
  LogInfo("stopped");
}

std::string ProxyServer::ProxyUrl(const std::string& url) {
  if (!g_running.load()) {
    return url;
  }
  if (url.rfind("http://", 0) != 0 && url.rfind("https://", 0) != 0) {
    return url;
  }

  std::string normalized = url;
  if (normalized.rfind("https://", 0) == 0) {
    // PoC：native 侧没有 TLS 依赖，回源降级为明文 HTTP（该 CDN 支持 206）
    normalized = "http://" + normalized.substr(8);
  }

  std::string id = std::to_string(g_next_id.fetch_add(1));
  {
    std::lock_guard<std::mutex> lock(g_urls_mutex);
    g_urls[id] = normalized;
  }
  return "http://127.0.0.1:" + std::to_string(g_port.load()) + "/" + id;
}
