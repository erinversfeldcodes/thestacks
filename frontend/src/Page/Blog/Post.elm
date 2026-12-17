module Page.Blog.Post exposing
    ( Model
    , Msg(..)
    , OutMsg(..)
    , init
    , initWithEffect
    , update
    , updateWithEffect
    , view
    )

import Api
import Components.BlockUserModal as BlockModal
import Components.BookAssociations as BookAssociations
import Components.Syndication as Syndication
import Effect exposing (Effect)
import Html exposing (Html, a, button, div, h1, h2, p, pre, span, text, textarea)
import Html.Attributes exposing (class, disabled, href, placeholder, value)
import Html.Events exposing (onClick, onInput)
import Http
import Json.Decode as Decode
import Navigation.Route as Route exposing (Route(..))
import Task
import Time
import Types.BlogPost exposing (BlogPost, Comment, commentAuthorId, commentBody, commentCreatedAt, commentId, commentReplies)
import Types.RemoteData exposing (RemoteData(..))
import Util.RelativeTime as RelativeTime


type alias Model =
    { postId : String
    , post : RemoteData Http.Error BlogPost
    , currentUserId : Maybe String
    , actionResult : RemoteData Http.Error ()
    , comments : RemoteData Http.Error (List Comment)
    , commentDraft : String
    , replyDraft : Maybe { parentId : String, body : String }
    , commentSubmitting : Bool
    , blockModal : Maybe BlockModal.Model
    , origin : String
    , syndication : Maybe Syndication.Model

    -- The reader's clock, fetched once on load, so the byline can read the
    -- post's age relative to now ("2 minutes ago"). `Nothing` until it resolves;
    -- the byline shows the plain date until then.
    , now : Maybe Time.Posix

    -- The owner's delete flow: a confirm step guards the irreversible DELETE.
    , deleteConfirming : Bool
    , deleting : RemoteData Http.Error ()
    }


type Msg
    = PostLoaded (Result Http.Error BlogPost)
    | SessionExpiryDetected
    | ConfirmAssociation String
    | DismissAssociation String
    | AssociationActionCompleted (Result Http.Error ())
    | CommentsLoaded (Result Http.Error (List Comment))
    | CommentDraftChanged String
    | ReplyClicked String
    | ReplyDraftChanged String
    | SubmitComment
    | SubmitReply String
    | CommentSubmitted (Result Http.Error Comment)
    | DeleteComment String
    | CommentDeleted (Result Http.Error ())
    | BlockModalMsg BlockModal.Msg
    | SyndicationMsg Syndication.Msg
    | EscapePressed
    | GotNow Time.Posix
    | RequestDeletePost
    | CancelDeletePost
    | ConfirmDeletePost
    | PostDeleted (Result Http.Error ())


type OutMsg
    = NoOut
    | SessionExpired
    | EscapeUnhandled
    | RequestCopy String
    | PostWasDeleted


init : String -> Maybe Api.Credentials -> Maybe String -> String -> ( Model, Cmd Msg )
init postId maybeToken currentUserId origin =
    let
        ( newModel, effect ) =
            initWithEffect postId maybeToken currentUserId origin
    in
    ( newModel, Effect.perform effect )


initWithEffect : String -> Maybe Api.Credentials -> Maybe String -> String -> ( Model, Effect Msg )
initWithEffect postId maybeToken currentUserId origin =
    ( { postId = postId
      , post = Loading
      , currentUserId = currentUserId
      , actionResult = NotAsked
      , comments = Loading
      , commentDraft = ""
      , replyDraft = Nothing
      , commentSubmitting = False
      , blockModal = Nothing
      , origin = origin
      , syndication = Nothing
      , now = Nothing
      , deleteConfirming = False
      , deleting = NotAsked
      }
    , Effect.Batch
        [ Effect.Custom (Task.perform GotNow Time.now)
        , Effect.public (Api.blogPostRequest postId)
            maybeToken
            Nothing
            (Api.resolveJson Types.BlogPost.blogPostShowDecoder >> PostLoaded)
        , Effect.public (Api.postCommentsRequest postId)
            maybeToken
            Nothing
            (Api.resolveJson
                (Decode.field "comments" (Decode.list Types.BlogPost.commentDecoder))
                >> CommentsLoaded
            )
        ]
    )


update : Msg -> Model -> Maybe Api.Credentials -> ( Model, Cmd Msg, OutMsg )
update msg model maybeToken =
    let
        ( newModel, effect, out ) =
            updateWithEffect msg model maybeToken
    in
    ( newModel, Effect.perform effect, out )


updateWithEffect : Msg -> Model -> Maybe Api.Credentials -> ( Model, Effect Msg, OutMsg )
updateWithEffect msg model maybeToken =
    case msg of
        SessionExpiryDetected ->
            ( model, Effect.None, SessionExpired )

        GotNow t ->
            ( { model | now = Just t }, Effect.None, NoOut )

        PostLoaded result ->
            case result of
                Ok post ->
                    let
                        ( syndication, syndicationCmd ) =
                            if model.currentUserId == Just post.userId then
                                Syndication.initWithEffect post.id model.origin post.syndicated maybeToken
                                    |> Tuple.mapFirst Just

                            else
                                ( Nothing, Effect.None )
                    in
                    ( { model
                        | post = Success post
                        , blockModal = blockModalFor model.currentUserId post
                        , syndication = syndication
                      }
                    , Effect.map SyndicationMsg syndicationCmd
                    , NoOut
                    )

                Err err ->
                    if Api.isUnauthorized err then
                        ( model, Effect.None, SessionExpired )

                    else
                        ( { model | post = Failure err }, Effect.None, NoOut )

        ConfirmAssociation associationId ->
            case maybeToken of
                Just token ->
                    ( { model | actionResult = Loading }
                    , Effect.authed
                        (Api.associationVerdictRequest model.postId associationId Api.ConfirmAssociation)
                        token
                        { onExpired = SessionExpiryDetected
                        , onResponse = Api.resolveWhatever >> AssociationActionCompleted
                        }
                    , NoOut
                    )

                Nothing ->
                    ( model, Effect.None, NoOut )

        DismissAssociation associationId ->
            case maybeToken of
                Just token ->
                    ( { model | actionResult = Loading }
                    , Effect.authed
                        (Api.associationVerdictRequest model.postId associationId Api.DismissAssociation)
                        token
                        { onExpired = SessionExpiryDetected
                        , onResponse = Api.resolveWhatever >> AssociationActionCompleted
                        }
                    , NoOut
                    )

                Nothing ->
                    ( model, Effect.None, NoOut )

        AssociationActionCompleted result ->
            case result of
                Ok _ ->
                    ( { model | actionResult = Success () }
                    , Effect.public (Api.blogPostRequest model.postId)
                        maybeToken
                        Nothing
                        (Api.resolveJson
                            Types.BlogPost.blogPostShowDecoder
                            >> PostLoaded
                        )
                    , NoOut
                    )

                Err err ->
                    if Api.isUnauthorized err then
                        ( model, Effect.None, SessionExpired )

                    else
                        ( { model | actionResult = Failure err }, Effect.None, NoOut )

        CommentsLoaded result ->
            case result of
                Ok comments ->
                    ( { model | comments = Success comments }, Effect.None, NoOut )

                Err err ->
                    if Api.isUnauthorized err then
                        ( model, Effect.None, SessionExpired )

                    else
                        ( { model | comments = Failure err }, Effect.None, NoOut )

        CommentDraftChanged draft ->
            ( { model | commentDraft = draft }, Effect.None, NoOut )

        ReplyClicked parentId ->
            ( { model | replyDraft = Just { parentId = parentId, body = "" } }, Effect.None, NoOut )

        ReplyDraftChanged body ->
            case model.replyDraft of
                Just draft ->
                    ( { model | replyDraft = Just { draft | body = body } }, Effect.None, NoOut )

                Nothing ->
                    ( model, Effect.None, NoOut )

        SubmitComment ->
            if String.trim model.commentDraft == "" then
                ( model, Effect.None, NoOut )

            else
                case maybeToken of
                    Just token ->
                        ( { model | commentSubmitting = True }
                        , Effect.authed
                            (Api.createCommentRequest model.postId model.commentDraft Nothing)
                            token
                            { onExpired = SessionExpiryDetected
                            , onResponse =
                                Api.resolveJson
                                    (Decode.field "comment" Types.BlogPost.commentDecoder)
                                    >> CommentSubmitted
                            }
                        , NoOut
                        )

                    Nothing ->
                        ( model, Effect.None, NoOut )

        SubmitReply parentId ->
            case model.replyDraft of
                Just draft ->
                    if String.trim draft.body == "" then
                        ( model, Effect.None, NoOut )

                    else
                        case maybeToken of
                            Just token ->
                                ( { model | commentSubmitting = True }
                                , Effect.authed
                                    (Api.createCommentRequest model.postId draft.body (Just parentId))
                                    token
                                    { onExpired = SessionExpiryDetected
                                    , onResponse =
                                        Api.resolveJson
                                            (Decode.field "comment" Types.BlogPost.commentDecoder)
                                            >> CommentSubmitted
                                    }
                                , NoOut
                                )

                            Nothing ->
                                ( model, Effect.None, NoOut )

                Nothing ->
                    ( model, Effect.None, NoOut )

        CommentSubmitted result ->
            case result of
                Ok _ ->
                    ( { model | commentSubmitting = False, commentDraft = "", replyDraft = Nothing }
                    , Effect.public (Api.postCommentsRequest model.postId)
                        maybeToken
                        Nothing
                        (Api.resolveJson
                            (Decode.field "comments" (Decode.list Types.BlogPost.commentDecoder))
                            >> CommentsLoaded
                        )
                    , NoOut
                    )

                Err err ->
                    if Api.isUnauthorized err then
                        ( model, Effect.None, SessionExpired )

                    else
                        ( { model | commentSubmitting = False }, Effect.None, NoOut )

        RequestDeletePost ->
            ( { model | deleteConfirming = True, deleting = NotAsked }, Effect.None, NoOut )

        CancelDeletePost ->
            ( { model | deleteConfirming = False }, Effect.None, NoOut )

        ConfirmDeletePost ->
            case maybeToken of
                Just token ->
                    ( { model | deleting = Loading }
                    , Effect.authed (Api.deleteBlogPostRequest model.postId)
                        token
                        { onExpired = SessionExpiryDetected
                        , onResponse = Api.resolveWhatever >> PostDeleted
                        }
                    , NoOut
                    )

                Nothing ->
                    ( model, Effect.None, NoOut )

        PostDeleted result ->
            case result of
                Ok _ ->
                    ( { model | deleting = Success () }, Effect.None, PostWasDeleted )

                Err err ->
                    -- Keep deleteConfirming True so the confirm view stays open with
                    -- the Failure error span shown and a retry/keep affordance — clearing
                    -- it dropped to the plain button and swallowed the failure silently.
                    ( { model | deleting = Failure err }, Effect.None, NoOut )

        DeleteComment commentId ->
            case maybeToken of
                Just token ->
                    ( model
                    , Effect.authed (Api.deleteCommentRequest commentId)
                        token
                        { onExpired = SessionExpiryDetected
                        , onResponse = Api.resolveWhatever >> CommentDeleted
                        }
                    , NoOut
                    )

                Nothing ->
                    ( model, Effect.None, NoOut )

        CommentDeleted result ->
            case result of
                Ok _ ->
                    ( model
                    , Effect.public (Api.postCommentsRequest model.postId)
                        maybeToken
                        Nothing
                        (Api.resolveJson
                            (Decode.field "comments" (Decode.list Types.BlogPost.commentDecoder))
                            >> CommentsLoaded
                        )
                    , NoOut
                    )

                Err err ->
                    if Api.isUnauthorized err then
                        ( model, Effect.None, SessionExpired )

                    else
                        ( model, Effect.None, NoOut )

        BlockModalMsg subMsg ->
            case model.blockModal of
                Just blockModal ->
                    let
                        ( newBlockModal, subCmd, outMsg ) =
                            BlockModal.updateWithEffect subMsg blockModal maybeToken
                    in
                    case outMsg of
                        BlockModal.NoOut ->
                            ( { model | blockModal = Just newBlockModal }
                            , Effect.map BlockModalMsg subCmd
                            , NoOut
                            )

                        BlockModal.UserBlocked ->
                            ( { model | blockModal = Just newBlockModal }
                            , Effect.Batch
                                [ Effect.map BlockModalMsg subCmd
                                , Effect.public (Api.blogPostRequest model.postId)
                                    maybeToken
                                    Nothing
                                    (Api.resolveJson
                                        Types.BlogPost.blogPostShowDecoder
                                        >> PostLoaded
                                    )
                                ]
                            , NoOut
                            )

                        BlockModal.SessionExpired ->
                            ( model, Effect.None, SessionExpired )

                        BlockModal.Dismissed ->
                            ( { model | blockModal = Just newBlockModal }
                            , Effect.map BlockModalMsg subCmd
                            , NoOut
                            )

                Nothing ->
                    ( model, Effect.None, NoOut )

        SyndicationMsg subMsg ->
            case model.syndication of
                Just syndicationModel ->
                    let
                        ( newSyndication, subCmd, outMsg ) =
                            Syndication.updateWithEffect subMsg syndicationModel maybeToken

                        baseModel =
                            { model | syndication = Just newSyndication }
                    in
                    case outMsg of
                        Syndication.NoOut ->
                            ( baseModel, Effect.map SyndicationMsg subCmd, NoOut )

                        Syndication.RequestCopy payload ->
                            ( baseModel, Effect.map SyndicationMsg subCmd, RequestCopy payload )

                        Syndication.SyndicatedChanged syndicated ->
                            ( { baseModel
                                | post =
                                    case baseModel.post of
                                        Success post ->
                                            Success { post | syndicated = syndicated }

                                        other ->
                                            other
                              }
                            , Effect.map SyndicationMsg subCmd
                            , NoOut
                            )

                        Syndication.SessionExpired ->
                            ( baseModel, Effect.None, SessionExpired )

                Nothing ->
                    ( model, Effect.None, NoOut )

        EscapePressed ->
            case model.blockModal of
                Just blockModal ->
                    let
                        ( newBlockModal, subCmd, outMsg ) =
                            BlockModal.updateWithEffect BlockModal.EscapePressed blockModal maybeToken
                    in
                    case outMsg of
                        BlockModal.Dismissed ->
                            ( { model | blockModal = Just newBlockModal }
                            , Effect.map BlockModalMsg subCmd
                            , NoOut
                            )

                        _ ->
                            ( model, Effect.None, EscapeUnhandled )

                Nothing ->
                    ( model, Effect.None, EscapeUnhandled )


{-| A block affordance is only offered to a signed-in reader who is not the
post's author (you can't block yourself). The confirmation names the author
using the post payload's `authorDisplayName`, falling back to a generic label
when it is absent (older payloads or an unloaded author association).
-}
blockModalFor : Maybe String -> BlogPost -> Maybe BlockModal.Model
blockModalFor currentUserId post =
    case currentUserId of
        Just uid ->
            if uid == post.userId then
                Nothing

            else
                Just
                    (BlockModal.init
                        { userId = post.userId
                        , displayName = authorLabel post
                        }
                    )

        Nothing ->
            Nothing


{-| The author's display name for the block confirmation, with a safe generic
fallback when the payload carries no name.
-}
authorLabel : BlogPost -> String
authorLabel post =
    if String.trim post.authorDisplayName == "" then
        "the author"

    else
        post.authorDisplayName


view : Model -> Html Msg
view model =
    div [ class "page page--blog-post" ]
        [ case model.post of
            NotAsked ->
                text ""

            Loading ->
                p [ class "loading" ] [ text "Loading post..." ]

            Failure err ->
                if Api.isNotFound err then
                    div [ class "blog-post__unavailable" ]
                        [ p [ class "blog-post__unavailable-text" ]
                            [ text "This post is no longer available." ]
                        ]

                else
                    p [ class "error" ] [ text "Could not load post. Please try again." ]

            Success post ->
                let
                    isOwner =
                        model.currentUserId == Just post.userId
                in
                div []
                    [ viewPost model.now post isOwner
                    , if isOwner then
                        viewDeletePost model

                      else
                        text ""
                    , case model.syndication of
                        Just syndicationModel ->
                            Html.map SyndicationMsg
                                (Syndication.view
                                    syndicationModel
                                    post.authorHandle
                                    (post.visibility == Types.BlogPost.Public && post.published)
                                )

                        Nothing ->
                            text ""
                    , case model.blockModal of
                        Just blockModal ->
                            Html.map BlockModalMsg (BlockModal.view blockModal)

                        Nothing ->
                            text ""
                    , viewComments model
                    ]
        ]


{-| The owner's delete control. A plain button that becomes a confirm first,
since the delete is irreversible; on success the shell routes away
(`PostWasDeleted` → "Your posts").
-}
viewDeletePost : Model -> Html Msg
viewDeletePost model =
    div [ class "blog-post__danger" ]
        (if model.deleteConfirming then
            [ span [] [ text "Delete this post? This can't be undone." ]
            , button
                [ class "btn btn--danger"
                , onClick ConfirmDeletePost
                , disabled (model.deleting == Loading)
                ]
                [ text
                    (if model.deleting == Loading then
                        "Deleting…"

                     else
                        "Delete post"
                    )
                ]
            , button
                [ class "btn btn--secondary"
                , onClick CancelDeletePost
                , disabled (model.deleting == Loading)
                ]
                [ text "Keep it" ]
            , case model.deleting of
                Failure _ ->
                    span [ class "error" ] [ text "Couldn't delete the post. Please try again." ]

                _ ->
                    text ""
            ]

         else
            [ button
                [ class "btn btn--danger"
                , onClick RequestDeletePost
                ]
                [ text "Delete post" ]
            ]
        )


viewPost : Maybe Time.Posix -> BlogPost -> Bool -> Html Msg
viewPost maybeNow post isOwner =
    div [ class "blog-post" ]
        [ div [ class "blog-post__header" ]
            [ h1 [ class "blog-post__title" ] [ text post.title ]
            , viewAuthorByline post
            , p [ class "blog-post__date" ] [ text (postAge maybeNow post.insertedAt) ]
            , if isOwner then
                a
                    [ href (Route.toPath (BlogEdit post.id))
                    , class "btn btn--secondary"
                    ]
                    [ text "Edit" ]

              else
                text ""
            ]
        , div [ class "blog-post__body" ]
            [ pre [ class "blog-post__content" ] [ text post.body ] ]
        , BookAssociations.view
            { associations = post.associations
            , isOwner = isOwner
            , outcome = post.associationOutcome
            , onConfirm = ConfirmAssociation
            , onDismiss = DismissAssociation
            }
        ]


{-| The post's age for the byline: relative to the reader's clock once it has
loaded ("2 minutes ago"), and the plain `YYYY-MM-DD` date until then — never the
raw datetime string the API sends.
-}
postAge : Maybe Time.Posix -> String -> String
postAge maybeNow iso =
    case maybeNow of
        Just now ->
            RelativeTime.relative now iso

        Nothing ->
            String.left 10 iso


{-| Render the author's name as a link to their public profile.

When the author handle is present the display name links to `/u/:handle`;
following the link to a ghost/blocked author still resolves to the profile
gate's "Reader not found" (defence in depth). When no handle is present (older
payloads or an unloaded author association) the name renders as plain text, and
when neither name nor handle is present the byline is omitted entirely.

-}
viewAuthorByline : BlogPost -> Html Msg
viewAuthorByline post =
    let
        name =
            if String.trim post.authorDisplayName == "" then
                "the author"

            else
                post.authorDisplayName
    in
    if String.trim post.authorHandle /= "" then
        p [ class "blog-post__byline" ]
            [ text "by "
            , a
                [ href (Route.toPath (Route.Profile post.authorHandle))
                , class "blog-post__author-link"
                ]
                [ text name ]
            ]

    else if String.trim post.authorDisplayName /= "" then
        p [ class "blog-post__byline" ]
            [ text "by ", span [ class "blog-post__author" ] [ text name ] ]

    else
        text ""


viewComments : Model -> Html Msg
viewComments model =
    div [ class "blog-post__comments" ]
        [ h2 [ class "comments__heading" ] [ text "Comments" ]
        , case model.comments of
            NotAsked ->
                text ""

            Loading ->
                p [ class "comments__loading" ] [ text "Loading comments..." ]

            Failure _ ->
                p [ class "comments__error" ] [ text "Could not load comments." ]

            Success comments ->
                div []
                    [ div [ class "comments__list" ]
                        (List.map (viewTopLevelComment model) comments)
                    , viewCommentForm model
                    ]
        ]


viewTopLevelComment : Model -> Comment -> Html Msg
viewTopLevelComment model comment =
    div [ class "comment" ]
        [ viewCommentBody model comment True
        , div [ class "comment__replies" ]
            (List.map (\reply -> viewCommentBody model reply False) (commentReplies comment))
        , case model.replyDraft of
            Just draft ->
                if draft.parentId == commentId comment then
                    viewReplyForm (commentId comment) draft.body

                else
                    text ""

            Nothing ->
                text ""
        ]


viewCommentBody : Model -> Comment -> Bool -> Html Msg
viewCommentBody model comment showReplyButton =
    let
        canDelete =
            case model.post of
                Success post ->
                    model.currentUserId == Just (commentAuthorId comment) || model.currentUserId == Just post.userId

                _ ->
                    model.currentUserId == Just (commentAuthorId comment)

        isPostAuthor =
            case model.post of
                Success post ->
                    commentAuthorId comment == post.userId

                _ ->
                    False
    in
    div [ class "comment__body" ]
        [ div [ class "comment__meta" ]
            [ if isPostAuthor then
                span [ class "comment__author-badge" ] [ text "(author)" ]

              else
                text ""
            , span [ class "comment__date" ] [ text (commentCreatedAt comment) ]
            ]
        , p [ class "comment__text" ] [ text (commentBody comment) ]
        , div [ class "comment__actions" ]
            [ if canDelete then
                button
                    [ class "btn btn--link comment__delete"
                    , onClick (DeleteComment (commentId comment))
                    ]
                    [ text "Delete" ]

              else
                text ""
            , if showReplyButton then
                button
                    [ class "btn btn--link comment__reply"
                    , onClick (ReplyClicked (commentId comment))
                    ]
                    [ text "Reply" ]

              else
                text ""
            ]
        ]


viewCommentForm : Model -> Html Msg
viewCommentForm model =
    if model.currentUserId /= Nothing then
        div [ class "comment-form" ]
            [ textarea
                [ class "comment-form__input"
                , placeholder "Leave a comment..."
                , onInput CommentDraftChanged
                , value model.commentDraft
                ]
                []
            , button
                [ class "btn btn--primary comment-form__submit"
                , onClick SubmitComment
                , disabled model.commentSubmitting
                ]
                [ text
                    (if model.commentSubmitting then
                        "Posting..."

                     else
                        "Post Comment"
                    )
                ]
            ]

    else
        text ""


viewReplyForm : String -> String -> Html Msg
viewReplyForm parentId body =
    div [ class "reply-form" ]
        [ textarea
            [ class "reply-form__input"
            , placeholder "Write a reply..."
            , onInput ReplyDraftChanged
            , value body
            ]
            []
        , button
            [ class "btn btn--primary reply-form__submit"
            , onClick (SubmitReply parentId)
            ]
            [ text "Post Reply" ]
        ]
