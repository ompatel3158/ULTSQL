cmake_minimum_required(VERSION 3.16)
project(ultsql_c C)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)

add_library(ultsql SHARED ultsql.c)
target_include_directories(ultsql PUBLIC ${CMAKE_CURRENT_SOURCE_DIR})
target_compile_definitions(ultsql PRIVATE ULTSQL_BUILD_SHARED=1)

if(UNIX AND NOT APPLE)
  target_link_libraries(ultsql PRIVATE pthread dl)
elseif(APPLE)
  target_link_libraries(ultsql PRIVATE pthread)
endif()

add_executable(test_ultsql_c test_ultsql_c.c)
target_link_libraries(test_ultsql_c PRIVATE ultsql)
target_compile_definitions(test_ultsql_c PRIVATE ULTSQL_USE_SHARED=1)
