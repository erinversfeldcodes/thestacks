module Page.Blog.MyPosts exposing
    ( Model
    , Msg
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
    -- an honest empty state rather than a request with no `user_id`.
    , signedIn : Bool
    }


type Msg
    = PostsLoaded (Result Http.Error (List BlogPost))


init : Maybe Api.Credentials -> Maybe String -> ( Model, Cmd Msg )
init maybeToken currentUserId =
    let
        ( model, effect ) =
            initWithEffect maybeToken currentUserId
    in
    ( model, Effect.perform effect )


{-| `init`, with its request as data so a harness can answer it.
-}
initWithEffect : Maybe Api.Credentials -> Maybe String -> ( Model, Effect Msg )
initWithEffect maybeToken currentUserId =
    case currentUserId of
        Just uid ->
            ( { posts = Loading, signedIn = True }
            , Effect.public (Api.authorPostsRequest uid)
                maybeToken
                Nothing
                (Api.resolveJson authorPostsDecoder >> PostsLoaded)
            )

        Nothing ->
            ( { posts = NotAsked, signedIn = False }, Effect.none )


authorPostsDecoder : Decoder (List BlogPost)
authorPostsDecoder =
    Decode.field "posts" (Decode.list blogPostDecoder)


update : Msg -> Model -> ( Model, Cmd Msg )
update msg model =
    case msg of
        PostsLoaded result ->
            ( { model | posts = fromResult result }, Cmd.none )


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
