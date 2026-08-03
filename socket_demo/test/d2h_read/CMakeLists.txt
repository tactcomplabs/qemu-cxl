add_executable(test-d2h-read-device
    test-d2h-read-device.c
)
target_link_libraries(test-d2h-read-device PRIVATE cxl-type2)

add_executable(test-d2h-read-host
    test-d2h-read-host.c
)
target_link_libraries(test-d2h-read-host PRIVATE cxl-type2)

# Not sure if we're going to be able to use CTest here
# We need both the host and device running simultaneously on different VMs
# Add the tests, just in case it will be useful later
add_test(NAME d2h_read_device COMMAND test-d2h-read-device)
add_test(NAME d2h_read_host   COMMAND test-d2h-read-host)
