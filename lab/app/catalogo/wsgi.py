"""Ponto de entrada do gunicorn: `gunicorn wsgi:app`."""

from catalogo import criar_app

app = criar_app()

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=8080)
