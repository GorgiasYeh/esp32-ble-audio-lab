# 純 C 元件：ESP-IDF 專案當 component 用；host 測試（test/）直接 add_subdirectory 外層也可用。
if(ESP_PLATFORM)
    idf_component_register(SRCS "src/bap_proto.c" INCLUDE_DIRS "include")
else()
    add_library(bap_proto STATIC src/bap_proto.c)
    target_include_directories(bap_proto PUBLIC include)
endif()
