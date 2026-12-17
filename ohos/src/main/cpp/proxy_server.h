#pragma once

#include <cstdint>
#include <string>

// 设备内 HTTP/1.1 转发代理，带磁盘分片缓存与 LRU 回收。
class ProxyServer {
 public:
  static ProxyServer& Instance();

  // 启动代理，返回实际监听端口；0 表示失败。cacheDir 为空或创建失败时退化为纯转发。
  int Start(const std::string& cacheDir, int64_t maxBytes);

  void Stop();

  // 把原始 URL 注册成一个本地代理地址；https 会降级为 http 回源（PoC 限制）。
  std::string ProxyUrl(const std::string& url);

 private:
  ProxyServer() = default;
};
