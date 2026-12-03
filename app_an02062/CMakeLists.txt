cmake_minimum_required(VERSION 3.21)
include($ENV{XMOS_CMAKE_PATH}/xcommon.cmake)
project(app_an02062)

set(AN02062_BOARD "XK-EVK-XU316" CACHE STRING "Board for the AN02062 example")
set_property(CACHE AN02062_BOARD PROPERTY STRINGS XK-EVK-XU316 XK-EVK-XU316-AIV)

set(APP_INCLUDES src src/eth_tcp)
set(APP_COMPILER_FLAGS -O3 -g -report -DUSE_XSCOPE=1 -fxscope)

if(AN02062_BOARD STREQUAL "XK-EVK-XU316")
    set(APP_HW_TARGET XK-EVK-XU316)
elseif(AN02062_BOARD STREQUAL "XK-EVK-XU316-AIV")
    set(APP_HW_TARGET XK-EVK-XU316-AIV.xn)
    set(APP_COMPILER_FLAGS_aiv ${APP_COMPILER_FLAGS} -DAN02062_AIV)
else()
    message(FATAL_ERROR "Unsupported AN02062_BOARD: ${AN02062_BOARD}")
endif()

set (APP_DEPENDENT_MODULES "lib_xud(4.0.1)"
                           "lib_logging(3.5.0)"
                           "lib_xassert(5.1.0)"
                          )

set(XMOS_SANDBOX_DIR ${CMAKE_CURRENT_LIST_DIR}/../..)

XMOS_REGISTER_APP()
