# 裝置邏輯（純 C + POSIX stdio）。韌體當 ESP-IDF component；host_sim 直接 add_subdirectory。
if(ESP_PLATFORM)
    idf_component_register(SRCS "src/bap_device.c" INCLUDE_DIRS "include" REQUIRES bap_proto)
else()
    add_library(bap_device STATIC src/bap_device.c)
    target_include_directories(bap_device PUBLIC include)
    target_link_libraries(bap_device PUBLIC bap_proto)
endif()
