module Page.Blog.MyPostsTest exposing (suite)

{-| What the author's-own-posts page asks for, and what an expired session means
to it.

Before the fix this page loaded through `Effect.public`, which carries no
`onExpired`, so a 401 rendered the generic "Could not load your posts" instead
of the shared re-login flow every other authenticated page routes to. It now
loads through `Effect.authed`, and these pin that behaviour: a 401 becomes
`SessionExpired`, a 500 stays an error the reader sees, and no credential sends
no request at all.

-}

import Api
import Dict
import Expect
import Http
import Page.Blog.MyPosts as MyPosts
import ProgramTest
import Test exposing (Test, describe, test)
import TestHelpers


token : Api.Credentials
token =
    TestHelpers.creds "my-posts-test-token"


endpoint : String
endpoint =
    "/api/blog/posts?user_id=u-1"


responseWith : Int -> Http.Response String
responseWith statusCode =
    Http.BadStatus_
        { url = endpoint
        , statusCode = statusCode
        , statusText = "Error"
        , headers = Dict.empty
        }
        "{\"error\":\"session_expired\"}"


respondWith : Int -> ProgramTest.ProgramTest TestHelpers.MyPostsTestModel MyPosts.Msg (ProgramTest.SimulatedEffect MyPosts.Msg) -> ProgramTest.ProgramTest TestHelpers.MyPostsTestModel MyPosts.Msg (ProgramTest.SimulatedEffect MyPosts.Msg)
respondWith statusCode =
    ProgramTest.simulateHttpResponse "GET" endpoint (responseWith statusCode)


suite : Test
suite =
    describe "the author's-own-posts page's answer to an ended session"
        [ test "a 401 on the owner read becomes a session-expiry signal to Main" <|
            \_ ->
                ProgramTest.start () (TestHelpers.myPostsProgram (Just token) (Just "u-1"))
                    |> respondWith 401
                    |> ProgramTest.expectModel
                        (\model -> Expect.equal MyPosts.SessionExpired model.lastOut)

        -- ⛔ ANTI-VACUITY: a 500 is a failure the reader is shown AS a failure,
        -- not a sign-out. If every response routed to SessionExpired the case
        -- above would pass while meaning nothing.
        , test "a 500 is not an expiry — the reader sees an error, not a sign-out" <|
            \_ ->
                ProgramTest.start () (TestHelpers.myPostsProgram (Just token) (Just "u-1"))
                    |> respondWith 500
                    |> ProgramTest.expectModel
                        (\model -> Expect.equal MyPosts.NoOut model.lastOut)

        -- ⚖️ Without a credential the page asks nothing, so an authenticated
        -- endpoint is never hit unauthenticated.
        , test "no credential means no request" <|
            \_ ->
                ProgramTest.start () (TestHelpers.myPostsProgram Nothing (Just "u-1"))
                    |> ProgramTest.expectModel
                        (\model -> Expect.equal MyPosts.NoOut model.lastOut)
        ]
