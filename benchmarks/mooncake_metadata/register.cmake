function(ucm_add_mooncake_metadata_bench)
  find_package(Threads REQUIRED)
  add_executable(ucm_mooncake_metadata_bench
                 "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/metadata_bench.cpp")
  target_compile_features(ucm_mooncake_metadata_bench PRIVATE cxx_std_20)
  target_link_libraries(ucm_mooncake_metadata_bench PRIVATE mooncake_store
                                                            gflags::gflags
                                                            Threads::Threads)
  if(BUILD_UNIT_TESTS)
    add_executable(ucm_mooncake_descriptor_plan_test
                   "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/descriptor_plan_test.cpp")
    target_compile_features(ucm_mooncake_descriptor_plan_test PRIVATE cxx_std_20)
    target_link_libraries(ucm_mooncake_descriptor_plan_test PRIVATE
                          mooncake_store gtest_main Threads::Threads)
    add_test(NAME ucm_mooncake_descriptor_plan_test
             COMMAND ucm_mooncake_descriptor_plan_test)
  endif()
endfunction()

cmake_language(DEFER CALL ucm_add_mooncake_metadata_bench)
