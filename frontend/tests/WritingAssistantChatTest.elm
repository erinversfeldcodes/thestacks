module WritingAssistantChatTest exposing (suite)

{-| `Api.resolveChat` lifts the single gated `message` frame out of the
assistant's Server-Sent-Events body. The `ack` and `done` frames carry nothing
the reader needs, so the resolver must select by event type — not grab the first
`data:` line — and a body with no `message` frame is a contract break surfaced as
an error, never a silently empty turn.
-}

import Api
import Api.Url
import Dict
import Expect
import Http
import Test exposing (Test, describe, test)


goodStatus : String -> Http.Response String
goodStatus body =
    Http.GoodStatus_
        { url = "/api/blog/posts/p1/chat"
        , statusCode = 200
        , statusText = "OK"
        , headers = Dict.empty
        }
        body


groundedStream : String
groundedStream =
    "event: ack\ndata: {\"post_id\":\"p1\"}\n\nevent: message\ndata: {\"response\":\"What pulls you to the moors?\",\"spans\":[\"the moors were cold and misty at dawn\"],\"grounded\":true,\"refused\":null,\"grounded_source\":\"corpus\",\"public_sources\":[]}\n\nevent: done\ndata: {}\n\n"


ungroundedStream : String
ungroundedStream =
    "event: ack\ndata: {\"post_id\":\"p1\"}\n\nevent: message\ndata: {\"response\":\"Tell me what you are trying to work out.\",\"spans\":[],\"grounded\":false,\"refused\":null,\"grounded_source\":\"none\",\"public_sources\":[]}\n\nevent: done\ndata: {}\n\n"


refusedStream : String
refusedStream =
    "event: ack\ndata: {\"post_id\":\"p1\"}\n\nevent: message\ndata: {\"response\":\"I won't write it for you.\",\"spans\":[],\"grounded\":null,\"refused\":\"ghostwriting\",\"grounded_source\":null,\"public_sources\":[]}\n\nevent: done\ndata: {}\n\n"


suite : Test
suite =
    describe "writing-assistant API"
        [ resolveChatSuite
        , feedbackRequestSuite
        ]


feedbackRequestSuite : Test
feedbackRequestSuite =
    describe "Api.feedbackRequest — rating one turn"
        [ test "POSTs to the post's feedback path" <|
            \_ ->
                let
                    spec =
                        Api.feedbackRequest "p1" 2 "down"
                in
                ( spec.method, Api.Url.toString spec.url )
                    |> Expect.equal ( "POST", "/api/blog/posts/p1/feedback" )
        , test "warmupRequest POSTs the dialogue warm-up path (matches the server route)" <|
            \_ ->
                ( Api.warmupRequest.method, Api.Url.toString Api.warmupRequest.url )
                    |> Expect.equal ( "POST", "/api/blog/assistant/warmup" )
        ]


resolveChatSuite : Test
resolveChatSuite =
    describe "Api.resolveChat — lifting the gated turn out of the SSE body"
        [ test "a grounded turn carries its response and its citation spans" <|
            \_ ->
                goodStatus groundedStream
                    |> Api.resolveChat
                    |> Expect.equal
                        (Ok
                            { response = "What pulls you to the moors?"
                            , spans = [ "the moors were cold and misty at dawn" ]
                            , grounded = Just True
                            , refused = Nothing
                            , groundedSource = Just "corpus"
                            , publicSources = []
                            }
                        )
        , test "an ungrounded turn has no citation spans and grounded False" <|
            \_ ->
                goodStatus ungroundedStream
                    |> Api.resolveChat
                    |> Result.map (\turn -> ( turn.spans, turn.grounded ))
                    |> Expect.equal (Ok ( [], Just False ))
        , test "a refused turn surfaces the refusal reason" <|
            \_ ->
                goodStatus refusedStream
                    |> Api.resolveChat
                    |> Result.map .refused
                    |> Expect.equal (Ok (Just "ghostwriting"))
        , test "a stream with no message frame is an error, not a silently empty turn" <|
            \_ ->
                goodStatus "event: ack\ndata: {\"post_id\":\"p1\"}\n\nevent: done\ndata: {}\n\n"
                    |> Api.resolveChat
                    |> Expect.err
        , test "an error frame surfaces its reason, so an unavailable backend is distinguishable from a hiccup" <|
            \_ ->
                goodStatus "event: ack\ndata: {\"post_id\":\"p1\"}\n\nevent: error\ndata: {\"reason\":\"dialogue_unavailable\"}\n\n"
                    |> Api.resolveChat
                    |> Expect.equal (Err (Http.BadBody "dialogue_unavailable"))
        ]
