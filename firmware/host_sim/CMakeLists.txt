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

# frame 位置索引測試（ADR 0014）：預設分塊推 > 1M frames；小分塊版另外編一份 bap_device 測換塊邊界。
add_executable(test_offsets test_offsets.c)
target_link_libraries(test_offsets bap_device)
add_library(bap_device_small_chunk STATIC ../components/bap_device/src/bap_device.c)
target_include_directories(bap_device_small_chunk PUBLIC ../components/bap_device/include)
target_compile_definitions(bap_device_small_chunk PUBLIC BAP_OFFSET_CHUNK_SHIFT=4)
target_link_libraries(bap_device_small_chunk PUBLIC bap_proto)
add_executable(test_offsets_small test_offsets.c)
target_link_libraries(test_offsets_small bap_device_small_chunk)
