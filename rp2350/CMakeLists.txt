# The firmware of picoruby-r2p2 with the RP2350 port of picoruby-ractor in it. R2P2's own CMakeLists.txt is read as it is, and
# the port is added to the program that it makes. firmware.rb calls this; the variables are those of R2P2, and
#   RACTOR_SOURCES   more files for the program
cmake_minimum_required(VERSION 3.22)
include(${PICORUBY_ROOT}/mrbgems/picoruby-r2p2/cmake/pico_sdk_import.cmake)
project(picoruby-ractor-rp2350 C CXX ASM)

add_subdirectory(${R2P2_GEM_DIR}/cmake r2p2)
get_directory_property(firmware DIRECTORY ${R2P2_GEM_DIR}/cmake DEFINITION PROJECT_NAME)
target_sources(${firmware} PRIVATE ${CMAKE_CURRENT_LIST_DIR}/../gems/picoruby-ractor/ports/rp2350/hal.c ${RACTOR_SOURCES})
target_link_libraries(${firmware} PRIVATE pico_multicore hardware_timer hardware_exception)
