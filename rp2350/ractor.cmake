# Adds the RP2350 port of picoruby-ractor to the firmware of picoruby-r2p2, whose files stay as they are:
#   cmake -S .../picoruby-r2p2/cmake -D CMAKE_PROJECT_INCLUDE=/path/to/picoruby-ractor/rp2350/ractor.cmake ...
# CMake reads this file after each project(), that of the pico-sdk too. The firmware's target is there when all is read.
get_property(ractor_added GLOBAL PROPERTY ractor_added)
if(NOT ractor_added AND CMAKE_CURRENT_SOURCE_DIR STREQUAL CMAKE_SOURCE_DIR)
  set_property(GLOBAL PROPERTY ractor_added TRUE)
  set(RACTOR_REPOSITORY ${CMAKE_CURRENT_LIST_DIR}/..)

  function(ractor_add target)
    target_sources(${target} PRIVATE ${RACTOR_REPOSITORY}/gems/picoruby-ractor/ports/rp2350/hal.c ${RACTOR_SOURCES})
    target_link_libraries(${target} PRIVATE pico_multicore hardware_timer hardware_flash hardware_exception)
    foreach(name mrb_task_disable_irq mrb_task_enable_irq mrb_hal_write mrb_hal_flush flash_range_erase flash_range_program
                 Machine_bootsel_pressed_q multicore_launch_core1 multicore_reset_core1 ${RACTOR_WRAPS})
      target_link_options(${target} PRIVATE -Wl,--wrap=${name})
    endforeach()
  endfunction()

  cmake_language(EVAL CODE "cmake_language(DEFER DIRECTORY [[${CMAKE_SOURCE_DIR}]] CALL ractor_add [[${PROJECT_NAME}]])")
endif()
