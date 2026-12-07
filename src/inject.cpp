// ongoings prompt hook (UserPromptSubmit)
// Whatever a UserPromptSubmit hook prints is added to Claude's context
// for that prompt, so we print the marker instructions.
//
// Build: g++ -O2 -std=c++17 -o ongoings-inject src/inject.cpp

#include <iostream>

int main() {
    std::cout <<
        "ongoings: if this task has more than one step, first decide how many steps it has. "
        "Then, at the start of each step and once when everything is finished, write a line on its own "
        "in exactly this format: [ongoings N/M] short step name - where N is the number of steps "
        "completed so far and M is the total, both as plain digits. Update M if the plan changes. "
        "For a quick one-step answer, write no marker.\n";
}
