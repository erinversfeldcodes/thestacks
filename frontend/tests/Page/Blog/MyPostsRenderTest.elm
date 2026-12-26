module Page.Blog.MyPostsRenderTest exposing (suite)

{-| How the author's-own-posts page RENDERS a loaded list of mixed drafts and
published posts.

`Page.Blog.MyPostsTest` covers the request and the session-expiry signal;
`Page.SeamEffectTest` covers the request URL. Neither drives the view, so the
one thing this surface exists to do — mark a draft, link a draft to the editor
and a published post to its reader view — was untested. This renders
`MyPosts.view` over a `RemoteData.Success` of one draft and one published post
and pins each of those.

⛔ ANTI-VACUITY. Presence alone is not enough: a page that stamped every post as
a draft, or linked every post to the editor, could pass a bare "a Draft badge
exists" check. So the badge is COUNTED (exactly one, for the one draft), the
published post is asserted to carry NO edit link, and the draft is asserted to
carry NO reader-view link. Remove the draft branch, or swap the two
destinations, and one of these reds.

-}

import Expect
import Html.Attributes
import Page.Blog.MyPosts as MyPosts
import Stacks.Api.V1.BlogResponses as Envelope
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector
import Types.BlogPost exposing (BlogPost, Visibility(..))
import Types.RemoteData exposing (RemoteData(..))


basePost : BlogPost
basePost =
    { id = "base"
    , userId = "u-1"
    , title = "Untitled"
    , body = "A paragraph of my own writing that the archive previews beneath the title."
    , visibility = Owner
    , published = False
    , insertedAt = "2026-03-29T12:00:00Z"
    , associations = []
    , authorDisplayName = "A Writer"
    , authorHandle = "a_writer"
    , syndicated = False
    , associationOutcome = Envelope.AssociationOutcomeUnspecified
    }


draftPost : BlogPost
draftPost =
    { basePost
        | id = "draft-1"
        , title = "My unfinished draft"
        , published = False
        , visibility = Owner
    }


publishedPost : BlogPost
publishedPost =
    { basePost
        | id = "pub-1"
        , title = "My published piece"
        , published = True
        , visibility = Public
    }


{-| The rendered page over a successful load of one draft and one published
post — the MIXED list every assertion below reads.
-}
rendered : Query.Single MyPosts.Msg
rendered =
    MyPosts.view { posts = Success [ draftPost, publishedPost ], signedIn = True }
        |> Query.fromHtml


suite : Test
suite =
    describe "Page.Blog.MyPosts renders a mixed list of drafts and published posts"
        [ test "a draft carries a Draft badge" <|
            \() ->
                rendered
                    |> Query.has
                        [ Selector.class "blog-archive__draft-badge"
                        , Selector.exactText "Draft"
                        ]
        , test "a draft links to the editor" <|
            \() ->
                rendered
                    |> Query.has
                        [ Selector.attribute (Html.Attributes.href "/blog/draft-1/edit") ]
        , test "a published post links to its reader view" <|
            \() ->
                rendered
                    |> Query.has
                        [ Selector.attribute (Html.Attributes.href "/blog/pub-1") ]

        -- ⛔ ANTI-VACUITY: exactly ONE Draft badge, for the one draft. A view
        -- that badged every post would count 2 and this reds; a view that
        -- rendered none would count 0 and this reds. It also proves the
        -- published post is NOT badged.
        , test "the Draft badge is rendered for the draft alone" <|
            \() ->
                rendered
                    |> Query.findAll [ Selector.class "blog-archive__draft-badge" ]
                    |> Query.count (Expect.equal 1)

        -- ⛔ ANTI-VACUITY: a published post must link to its reader view, never
        -- the editor. If the published/draft destinations were swapped, this
        -- edit link would exist and this reds — while the three presence checks
        -- above would all still pass.
        , test "a published post does NOT link to the editor" <|
            \() ->
                rendered
                    |> Query.hasNot
                        [ Selector.attribute (Html.Attributes.href "/blog/pub-1/edit") ]

        -- ⛔ ANTI-VACUITY: a draft must link to the editor, never its reader
        -- view (the reader view of an unpublished post is a dead end).
        , test "a draft does NOT link to its reader view" <|
            \() ->
                rendered
                    |> Query.hasNot
                        [ Selector.attribute (Html.Attributes.href "/blog/draft-1") ]
        ]
