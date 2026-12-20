cmake_minimum_required(VERSION 3.21)
include($ENV{XMOS_CMAKE_PATH}/xcommon.cmake)
project(app_an02062)

set(APP_HW_TARGET XK-EVK-XU316)

set(APP_INCLUDES src src/eth_tcp)

# Two HTTP buffers are enough for one page, whose poll of the buttons can
# overlap an LED change: the script and style sheet are sent without one.
set(APP_COMPILER_FLAGS
    -O3 -g -report -DUSE_XSCOPE=1 -fxscope -DNCM_UIP_BUFFERS=2
    -DNCM_PRODUCT_ID=0x0151
)

set (APP_DEPENDENT_MODULES "lib_xud(4.0.1)"
                           "lib_logging(3.5.0)"
                           "lib_xassert(5.1.0)"
                           "lib_uip"
                          )

set(XMOS_SANDBOX_DIR ${CMAKE_CURRENT_LIST_DIR}/../..)

XMOS_REGISTER_APP()
