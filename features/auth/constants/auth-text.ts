export const AUTH_TEXT = {
  dialog: {
    title: "Увійти",
    description: "Введіть свої облікові дані, щоб продовжити.",
    email: "Email",
    password: "Пароль",
    submitting: "Вхід...",
    submit: "Увійти",
    emailPlaceholder: "admin@test.com",
  },

  userMenu: {
    profile: "Профіль",
    logout: "Вийти",
  },

  error: {
    unauthorized: "Неавторизований користувач",
    credentials: "Недійсні облікові дані",
    forbidden: "Заборонено",
    invalid: "Неправильна електронна адреса або пароль",
    network:
      "Немає з'єднання із сервером. Перевірте інтернет і спробуйте ще раз.",
  },
} as const;
