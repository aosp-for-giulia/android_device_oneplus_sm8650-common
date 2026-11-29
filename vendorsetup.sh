if ! (top=$(gettop) && bash "$top/device/oneplus/sm8650-common/lunaris-patches.sh" "$top"); then
    echo "Lunaris patches could not all be applied. See the Git output above." >&2
fi
