cmake_minimum_required(VERSION 3.21)
project(steer-qt LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_AUTOMOC ON)

find_package(Qt6 REQUIRED COMPONENTS Widgets Network)

add_executable(steer-qt
    src/main.cpp
    src/Charts.h
    src/Charts.cpp
    src/SteerClient.h
    src/SteerClient.cpp
    src/MainWindow.h
    src/MainWindow.cpp
)

target_link_libraries(steer-qt PRIVATE Qt6::Widgets Qt6::Network)

install(TARGETS steer-qt RUNTIME DESTINATION bin)
