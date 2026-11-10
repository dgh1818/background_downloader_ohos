cmake_minimum_required(VERSION 3.5)

project(background_downloader_upload)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

function(background_downloader_dedupe_linker_flags cache_var cache_doc)
    if(NOT DEFINED ${cache_var})
        return()
    endif()

    set(_raw_flags "${${cache_var}}")
    if(_raw_flags STREQUAL "")
        return()
    endif()

    separate_arguments(_flag_list NATIVE_COMMAND "${_raw_flags}")
    set(_deduped_flags "")
    foreach(_flag IN LISTS _flag_list)
        if(NOT _flag IN_LIST _deduped_flags)
            list(APPEND _deduped_flags "${_flag}")
        endif()
    endforeach()

    string(REPLACE ";" " " _joined_flags "${_deduped_flags}")
    if(NOT _joined_flags STREQUAL _raw_flags)
        set(${cache_var} "${_joined_flags}" PARENT_SCOPE)
        set(${cache_var} "${_joined_flags}" CACHE STRING "${cache_doc}" FORCE)
    endif()
endfunction()

background_downloader_dedupe_linker_flags(CMAKE_SHARED_LINKER_FLAGS "Global shared linker flags")
background_downloader_dedupe_linker_flags(CMAKE_MODULE_LINKER_FLAGS "Global module linker flags")
background_downloader_dedupe_linker_flags(CMAKE_EXE_LINKER_FLAGS "Global executable linker flags")

set(BACKGROUND_DOWNLOADER_LIBS_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../../../libs/${OHOS_ARCH}")
set(BACKGROUND_DOWNLOADER_CURL_INCLUDE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../../../third_party/curl/include")
set(BACKGROUND_DOWNLOADER_LIBCURL "${BACKGROUND_DOWNLOADER_LIBS_DIR}/libcurl.so")

if(NOT EXISTS "${BACKGROUND_DOWNLOADER_CURL_INCLUDE_DIR}/curl/curl.h")
    message(FATAL_ERROR "Missing vendored curl headers at ${BACKGROUND_DOWNLOADER_CURL_INCLUDE_DIR}.")
endif()

if(NOT EXISTS "${BACKGROUND_DOWNLOADER_LIBCURL}")
    message(FATAL_ERROR "Missing libcurl.so at ${BACKGROUND_DOWNLOADER_LIBCURL}.")
endif()

add_library(background_downloader_upload SHARED
    background_downloader_upload.cpp
)

target_include_directories(background_downloader_upload PRIVATE
    "${BACKGROUND_DOWNLOADER_CURL_INCLUDE_DIR}"
)

target_link_libraries(background_downloader_upload PUBLIC
    ace_napi.z
)

target_link_libraries(background_downloader_upload PRIVATE
    "${BACKGROUND_DOWNLOADER_LIBCURL}"
    net_connection
)