#include <napi/native_api.h>

#include <string>

#include "proxy_server.h"

namespace {

std::string GetString(napi_env env, napi_value value) {
  size_t length = 0;
  if (napi_get_value_string_utf8(env, value, nullptr, 0, &length) != napi_ok || length == 0) {
    return "";
  }
  std::string text(length, '\0');
  size_t copied = 0;
  napi_get_value_string_utf8(env, value, &text[0], length + 1, &copied);
  text.resize(copied);
  return text;
}

int64_t GetInt64(napi_env env, napi_value value) {
  int64_t result = 0;
  napi_get_value_int64(env, value, &result);
  return result;
}

napi_value Start(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value args[2] = {nullptr, nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

  std::string cache_dir;
  int64_t max_bytes = 0;
  if (argc > 0 && args[0] != nullptr) {
    cache_dir = GetString(env, args[0]);
  }
  if (argc > 1 && args[1] != nullptr) {
    max_bytes = GetInt64(env, args[1]);
  }

  int port = ProxyServer::Instance().Start(cache_dir, max_bytes);
  napi_value result = nullptr;
  napi_create_int32(env, port, &result);
  return result;
}

napi_value Stop(napi_env env, napi_callback_info info) {
  ProxyServer::Instance().Stop();
  napi_value result = nullptr;
  napi_get_undefined(env, &result);
  return result;
}

napi_value ProxyUrl(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

  std::string url;
  if (argc > 0 && args[0] != nullptr) {
    url = GetString(env, args[0]);
  }

  std::string proxied = ProxyServer::Instance().ProxyUrl(url);
  napi_value result = nullptr;
  napi_create_string_utf8(env, proxied.c_str(), proxied.size(), &result);
  return result;
}

napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor descriptors[] = {
      {"start", nullptr, Start, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"stop", nullptr, Stop, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"proxyUrl", nullptr, ProxyUrl, nullptr, nullptr, nullptr, napi_default, nullptr},
  };
  napi_define_properties(env, exports, sizeof(descriptors) / sizeof(descriptors[0]), descriptors);
  return exports;
}

napi_module proxy_module = {
    1,
    0,
    nullptr,
    Init,
    "player_kit_proxy",
    nullptr,
    {0},
};

}  // namespace

extern "C" __attribute__((constructor)) void RegisterProxyModule() {
  napi_module_register(&proxy_module);
}
