module Page.Blog.MyPosts exposing
    ( Model
    , Msg
    , OutMsg(..)
    , init
    , initWithEffect
    , update
    , view
    )

{-| The author's own posts — drafts AND published — in one place.

The blog archive (`Page.Blog.Archive`) is the PUBLIC discovery feed: it calls
`GET /api/blog/posts` with no `user_id`, so it only ever shows published posts
across all authors. This page calls the owner-scoped branch
(`GET /api/blog/posts?user_id=<me>`, `Blog.list_user_posts`), which for the
owner skips the `published_at` filter and returns drafts too — the one surface
from which a saved draft is reachable. A draft (`not post.published`) links to
the editor; a published post links to its reader view.

The owner-scoped read is authenticated, so it goes through `Effect.authed`: an
expired session raises `SessionExpired` to `Main`, which runs the shared
re-login flow every other authenticated page uses, rather than rendering the
generic "Could not load your posts" error a dead session would otherwise show.

-}

import Api
import Components.VisibilityBadge as VisibilityBadge
import Effect exposing (Effect)
import Html exposing (Html, a, div, h1, h2, li, p, span, text, ul)
import Html.Attributes exposing (class, href)
import Http
import Json.Decode as Decode exposing (Decoder)
import Navigation.Route as Route exposing (Route(..))
import Page.Blog.Archive exposing (previewOf)
import Types.BlogPost exposing (BlogPost, blogPostDecoder, visibilityToString)
import Types.RemoteData exposing (RemoteData(..))


type alias Model =
    { posts : RemoteData Http.Error (List BlogPost)

    -- Whether we have a signed-in author to ask about. The route is auth-gated
    -- (`requiresAuth`), so in practice this is always True; the False branch is
    -- an honest empty state rather than an authenticated request sent without a
    -- credential.
    , signedIn : Bool
    }


type Msg
    = PostsLoaded (Result Http.Error (List BlogPost))
    | SessionExpiryDetected


{-| Raised to `Main` when the owner-scoped read meets an expired session, so the
shared re-login flow runs instead of a generic error — the same contract the
other authenticated pages carry.
-}
type OutMsg
    = NoOut
    | SessionExpired


init : Maybe Api.Credentials -> Maybe String -> ( Model, Cmd Msg )
init maybeToken currentUserId =
    let
        ( model, effect ) =
            initWithEffect maybeToken currentUserId
    in
    ( model, Effect.perform effect )


{-| `init`, with its request as data so a harness can answer it — including
handing it a 401 and watching it route to `SessionExpiryDetected`. The read is
authenticated, so it needs both a token and the owner's id; without either the
page shows its signed-out empty state rather than an unauthenticated request.
-}
initWithEffect : Maybe Api.Credentials -> Maybe String -> ( Model, Effect Msg )
initWithEffect maybeToken currentUserId =
    case ( maybeToken, currentUserId ) of
        ( Just token, Just uid ) ->
            ( { posts = Loading, signedIn = True }
            , Effect.authed (Api.authorPostsRequest uid)
                token
                { onExpired = SessionExpiryDetected
                , onResponse = Api.resolveJson authorPostsDecoder >> PostsLoaded
                }
            )

        _ ->
            ( { posts = NotAsked, signedIn = False }, Effect.none )


authorPostsDecoder : Decoder (List BlogPost)
authorPostsDecoder =
    Decode.field "posts" (Decode.list blogPostDecoder)


update : Msg -> Model -> ( Model, Cmd Msg, OutMsg )
update msg model =
    case msg of
        PostsLoaded result ->
            ( { model | posts = fromResult result }, Cmd.none, NoOut )

        SessionExpiryDetected ->
            -- No effect to perform; the session-expiry signal is carried out to
            -- Main as the OutMsg, where the shared re-login flow runs.
            ( model, Cmd.none, SessionExpired )


fromResult : Result Http.Error (List BlogPost) -> RemoteData Http.Error (List BlogPost)
fromResult result =
    case result of
        Ok posts ->
            Success posts

        Err err ->
            Failure err


view : Model -> Html Msg
view model =
    div [ class "page page--blog-archive" ]
        [ div [ class "blog-archive__header" ]
            [ h1 [ class "page__title" ] [ text "Your posts" ]
            , a [ href (Route.toPath BlogNew), class "btn btn--primary" ]
                [ text "New Post" ]
            ]
        , div [ class "blog-archive__content" ]
            [ if not model.signedIn then
                p [ class "blog-archive__empty" ]
                    [ text "Sign in to see your posts." ]

              else
                case model.posts of
                    NotAsked ->
                        text ""

                    Loading ->
                        p [ class "loading" ] [ text "Loading your posts..." ]

                    Failure _ ->
                        p [ class "error" ] [ text "Could not load your posts. Please try again." ]

                    Success posts ->
                        if List.isEmpty posts then
                            p [ class "blog-archive__empty" ]
                                [ text "You haven't written anything yet. Start a new post above." ]

                        else
                            ul [ class "blog-archive__list" ]
                                (List.map viewMyPost posts)
            ]
        ]


{-| A draft links to the editor (the one way back to it); a published post links
to its reader view. A draft is marked plainly; a published post shows its
visibility.
-}
viewMyPost : BlogPost -> Html Msg
viewMyPost post =
    let
        destination =
            if post.published then
                Route.BlogPost post.id

            else
                Route.BlogEdit post.id
    in
    li [ class "blog-archive__item" ]
        [ a [ href (Route.toPath destination), class "blog-archive__link" ]
            [ div [ class "blog-archive__item-header" ]
                [ h2 [ class "blog-archive__item-title" ] [ text post.title ]
                , if post.published then
                    VisibilityBadge.view (visibilityToString post.visibility)

                  else
                    span [ class "blog-archive__draft-badge" ] [ text "Draft" ]
                ]
            , p [ class "blog-archive__item-meta" ]
                [ span [ class "blog-archive__item-date" ] [ text post.insertedAt ] ]
            , p [ class "blog-archive__item-preview" ] [ text (previewOf post.body) ]
            ]
        ]
