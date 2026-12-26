#!/usr/bin/env nu

# Verify the blocking Markdown prose rules with Vale.
use std/assert
use lib.nu [fail]

let directory = ^mktemp --directory
let document = $directory | path join prose.md

try {
    for case in [
        {name: 'contraction' text: "The API doesn't return private rows." check: DataProxy.Contractions}
        {name: 'long sentence' text: 'The service reads each table and checks its columns and permissions before it sends the request to the database and returns the result to the client.' check: DataProxy.SentenceLength}
        {name: 'curly contraction' text: 'The API doesn’t return private rows.' check: DataProxy.Contractions}
        {name: 'sentence limit' text: 'The service reads each table and checks its columns and permissions before it sends the request to the database and returns results to authorized clients.' check: ''}
        {name: 'sentence over limit' text: 'The service reads each table and checks its columns and permissions before it sends the request to the database and returns results only to authorized clients.' check: DataProxy.SentenceLength}
        {name: 'long paragraph' text: 'The API reads data. It checks permissions. It selects rows. It sends requests. It receives results. It writes logs. It returns answers.' check: DataProxy.ParagraphLength}
        {name: 'quoted sentences' text: '“The API reads data.” “It checks permissions.” “It selects rows.” “It sends requests.” “It receives results.” “It writes logs.” “It returns answers.”' check: DataProxy.ParagraphLength}
        {name: 'unfinished final sentence' text: 'The API reads data. It checks permissions. It selects rows. It sends requests. It receives results. It writes logs. It returns answers' check: DataProxy.ParagraphLength}
        {name: 'product name' text: 'Duckdb returns rows.' check: DataProxy.Terms}
        {name: 'word choice' text: 'The service responds at once.' check: DataProxy.Terms}
        {name: 'semicolon' text: 'The service reads rows; it returns data.' check: Microsoft.Semicolon}
        {name: 'six sentences' text: 'The API reads data. It checks permissions. It selects rows. It sends requests. It receives results. It returns answers.' check: ''}
        {name: 'separate paragraphs' text: "The API reads data. It checks permissions. It selects rows. It sends requests.\n\nThe API reads data. It checks permissions. It selects rows. It returns answers." check: ''}
        {name: 'inline identifiers' text: 'The API calls `config.current()`. It reads `schemas.export()`. It checks permissions. It sends requests. It writes logs. It returns answers.' check: ''}
        {name: 'possessive' text: "A client's token controls access." check: ''}
        {name: 'code example' text: "```text\nThe API doesn't return rows; it reports an error.\n```" check: ''}
    ] {
        $case.text | save --force $document
        let result = ^vale --config=.vale.ini --output=JSON --minAlertLevel=error $document | complete
        if $case.check == '' {
            assert equal $result.exit_code 0 $case.name
        } else {
            assert equal $result.exit_code 1 $case.name
            let alerts = $result.stdout | from json | values | flatten
            assert ($alerts | any {|alert| $alert.Check == $case.check and $alert.Severity == error }) $case.name
        }
    }
    rm --recursive $directory
} catch {|err|
    rm --recursive $directory
    fail $err.msg
}
