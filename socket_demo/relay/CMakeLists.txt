add_executable(relay
    relay.c
)
target_link_libraries(relay PRIVATE cxl-type2)
