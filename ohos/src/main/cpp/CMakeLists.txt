cmake_minimum_required(VERSION 3.5.0)
project(player_kit_proxy)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

add_library(player_kit_proxy SHARED
    napi_init.cpp
    proxy_server.cpp
)

target_link_libraries(player_kit_proxy PUBLIC
    libace_napi.z.so
    libhilog_ndk.z.so
)

target_compile_options(player_kit_proxy PRIVATE -Wall -Wextra -Wno-unused-parameter)
