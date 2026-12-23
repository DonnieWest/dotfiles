#!/usr/bin/osascript
set audio to "/opt/homebrew/bin/SwitchAudioSource -t output "
try
    set outputs to paragraphs of (do shell script audio & "-a")
    set currentOutput to do shell script audio & "-c"
    set selectionList to choose from list outputs with title "Audio output" with prompt "Play through:" default items {currentOutput} OK button name "Switch"
    if selectionList is false then return
    set targetOutput to item 1 of selectionList
    if targetOutput is currentOutput then return
    do shell script audio & "-s " & quoted form of targetOutput
    if (do shell script audio & "-c") is not targetOutput then error "The selected output is unavailable."
on error messageText number errorNumber
    if errorNumber is not -128 then display alert "Couldn’t select audio output" message messageText
end try
