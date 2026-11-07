# 韌體裝置邏輯的 host 模擬器（Swift 自我測試用）。
#   cmake -S firmware/host_sim -B firmware/host_sim/build -G Ninja && cmake --build firmware/host_sim/build
cmake_minimum_required(VERSION 3.16)
project(bap_devsim C)
set(CMAKE_C_STANDARD 99)
add_compile_options(-Wall -Wextra -Werror -D_POSIX_C_SOURCE=200809L -D_DARWIN_C_SOURCE)
add_subdirectory(../components/bap_proto bap_proto)
add_subdirectory(../components/bap_device bap_device)
add_executable(bap_devsim main.c)
target_link_libraries(bap_devsim bap_device)
