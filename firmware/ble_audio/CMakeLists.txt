cmake_minimum_required(VERSION 3.16)
# 共用的純 C 元件（協定、裝置邏輯）與 host 測試共用
set(EXTRA_COMPONENT_DIRS ../components)
include($ENV{IDF_PATH}/tools/cmake/project.cmake)
project(ble_audio)
